// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    IIndexFactory,
    IRebalancer,
    IFeeSplitter,
    IIndexHook,
    IIndexLens,
    IPriceModule,
    IComponentRegistry,
    IUniversalRouter,
    IPermit2Allowance,
    PoolKey,
    IIndexVault
} from "../../src/bankr/IBankr.sol";
import {BankrTrade} from "../../src/bankr/BankrTrade.sol";

/// @notice Selectors of the Bankr errors the tests expect (from Bankr's ABIs).
library BankrErrors {
    bytes4 internal constant NOT_INDEX_REBALANCER = bytes4(keccak256("NotIndexRebalancer()"));
    bytes4 internal constant NOT_MANUAL = bytes4(keccak256("NotManual()"));
    bytes4 internal constant INVALID_TARGETS = bytes4(keccak256("InvalidTargets()"));
    bytes4 internal constant TURNOVER_TOO_LOW = bytes4(keccak256("TurnoverTooLow(uint256)"));
    bytes4 internal constant PLAN_IN_PROGRESS = bytes4(keccak256("PlanInProgress()"));
    bytes4 internal constant SEED_LOCKED = bytes4(keccak256("SeedLocked(uint256)"));
    bytes4 internal constant SYMBOL_TAKEN = bytes4(keccak256("SymbolTaken(address)"));
}

/// @notice Base mainnet addresses and a pinned fork for every fork test.
abstract contract BaseFork is Test {
    // Pinned inside the US session on 2026-11-12 so every stock has a fresh price.
    /// 2026-11-30, 18:25 UTC: the US stock market is open, so Bankr's stock
    /// indexes have fresh prices. After the DAC kernel's deployment on Base
    /// (block 64,324,990) and Bankr's Launch v4 contracts.
    uint256 internal constant FORK_BLOCK = 64_363_830;

    // Bankr index stack (contracts commit 5bef984)
    IIndexFactory internal constant FACTORY = IIndexFactory(0x49a3A6D33110425099A9f070d22f576f592b46eB);
    IIndexHook internal constant HOOK = IIndexHook(0x2Fd0ba044Faa96A9d1B0f010C0Dac3F696aA2888);
    IRebalancer internal constant REBALANCER = IRebalancer(0x6Eb0384bFA45dC637ec27f96Ba8898620a3Dcb66);
    IFeeSplitter internal constant FEE_SPLITTER = IFeeSplitter(0x9a926c8435074B18D14EC8c11C3912681a112d99);
    IIndexLens internal constant LENS = IIndexLens(0x0E19BDeB4EF2443413926b9Daa72E484f63BB72b);
    IComponentRegistry internal constant REGISTRY = IComponentRegistry(0xDE72f09Bf147d241854A3D554D763C35774c92B6);
    IPriceModule internal constant PRICE_MODULE = IPriceModule(0xb9E0157850D5646A6D317681e3b9f1AA415aE17f);

    // Uniswap
    address internal constant POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    IUniversalRouter internal constant ROUTER = IUniversalRouter(0x6fF5693b99212Da76ad316178A184AB56D299b43);
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    // Tokens
    IERC20 internal constant USDC = IERC20(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant NVDA = 0xb20000000000000000000078ee7ce2fE4908108C;
    address internal constant AMZN = 0xb200000000000000000000d9192b6B456483C2E8;
    address internal constant MSFT = 0xB200000000000000000000Ab99cFa739E253872B;
    address internal constant GOOGL = 0xb2000000000000000000002D0BA3164cc74f58B7;
    address internal constant META = 0xb2000000000000000000008bC8786B856E61707C;
    address internal constant AAPL = 0xb200000000000000000000C2e324d24d7eEcd1fb;
    address internal constant TSLA = 0xb2000000000000000000001e800a7f5189430cD0;

    // Crypto components: ordinary ERC-20s, so they execute in a local fork.
    // (Stock tokens are B20 native precompiles with no EVM bytecode; see README.)
    address internal constant AERO = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address internal constant BNKR = 0x22aF33FE49fD1Fa80c7149773dDe5890D3c76F3b;
    address internal constant VVV = 0xacfE6019Ed1A7Dc6f7B508C02d1b04ec88cC21bf;
    address internal constant DRB = 0x3ec2156D4c0A9CBdAB4a016633b7BcF6a8d68Ea2;

    // Existing crypto-only indexes used as attach targets
    address internal constant BBULL = 0x4dA646F0D27bEc4731e92429e5073E89C94585B4; // Manual, fee 50
    address internal constant BBULL_OWNER = 0xa384b2Eb96e10ada169291cD04Ee6A157781146a;
    address internal constant BSTACK = 0x400b5727984bDacAAAD522524C4aB03184e8E7e4; // Auto monthly, fee 50
    address internal constant BSTACK_OWNER = 0x812DB9B2691A457b67Eb72f6B76A7fb4413D33F7;

    function forkBase() internal {
        vm.createSelectFork(vm.rpcUrl("base"), FORK_BLOCK);
    }

    /// @dev The v4 PoolManager holds millions of USDC; pull test funds from it.
    function fundUsdc(address to, uint256 amount) internal {
        vm.prank(POOL_MANAGER);
        USDC.transfer(to, amount);
    }

    /// @dev A funded contract account that can trade the index through the router.
    function newTrader(uint256 usdcAmount) internal returns (Trader t) {
        t = new Trader();
        fundUsdc(address(t), usdcAmount);
        t.approveRouter(address(USDC), PERMIT2, address(ROUTER));
    }

    function buy(Trader t, address vault, uint256 usdcIn) internal returns (uint256 sharesOut) {
        (PoolKey memory key,) = HOOK.poolsOf(vault);
        uint256 before = IERC20(vault).balanceOf(address(t));
        t.swap(ROUTER, key, address(USDC), uint128(usdcIn), 0);
        sharesOut = IERC20(vault).balanceOf(address(t)) - before;
    }
}

/// @notice An account-like helper that trades through the router with its own balance.
contract Trader {
    function approveRouter(address token, address permit2, address router) external {
        IERC20(token).approve(permit2, type(uint256).max);
        IPermit2Allowance(permit2).approve(token, router, type(uint160).max, type(uint48).max);
    }

    function swap(IUniversalRouter router, PoolKey calldata key, address tokenIn, uint128 amountIn, uint128 minOut)
        external
    {
        BankrTrade.swapExactIn(router, key, tokenIn, amountIn, minOut, block.timestamp);
    }

    function exec(address target, bytes calldata data) external returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }
}

interface IPoolManagerUnlock {
    function unlock(bytes calldata data) external returns (bytes memory);
}

/// @notice Makes a call from inside a Uniswap PoolManager unlock, as any
///         contract can. Given an index it holds a unit of, it redeems that
///         unit first: for the rest of the unlock Bankr then takes the index
///         for unsettled and reports no value for it.
contract InsideUnlock {
    address internal immutable poolManager;

    constructor(address poolManager_) {
        poolManager = poolManager_;
    }

    function run(address index, address target, bytes calldata data) external {
        IPoolManagerUnlock(poolManager).unlock(abi.encode(index, target, data));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == poolManager);
        (address index, address target, bytes memory data) = abi.decode(raw, (address, address, bytes));
        if (index != address(0)) {
            IIndexVault(index).redeem(1, address(this), new address[](0), new uint256[](0), new address[](0));
        }
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        return "";
    }
}
