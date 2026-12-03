// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {SAFE7579, SAFE_L2_SINGLETON, SAFE_PROXY_FACTORY, ISafe, ISafeProxyFactory} from "../src/interfaces/ISafe.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseSubVaults, MortiseChildSetup} from "../src/MortiseSubVaults.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseDepositRouter} from "../src/MortiseDepositRouter.sol";
import {PonsV2Adapter} from "../src/adapters/PonsV2Adapter.sol";
import {AaveV3Adapter} from "../src/adapters/AaveV3Adapter.sol";
import {LayerZeroOftAdapter} from "../src/adapters/LayerZeroOftAdapter.sol";
import {X402Adapter} from "../src/adapters/X402Adapter.sol";
import {MortiseX402Escrow} from "../src/MortiseX402Escrow.sol";
import {MortiseDeploy} from "../script/MortiseDeploy.s.sol";
import {Roots} from "./Roots.sol";

interface IGateOf {
    function GATE() external view returns (address);
}

/// @notice The deployment script on a Robinhood Chain fork: every contract at its predicted address and wired to
/// the others, Safe7579 at its canonical address, a vault created through the deployed factory, and a second run
/// that changes nothing.
contract MortiseDeployForkTest is Test {
    MortiseDeploy internal script;
    address internal owner;
    address internal treasury;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        script = new MortiseDeploy();
        owner = makeAddr("router owner");
        treasury = makeAddr("fee recipient");
    }

    function test_DeploysAndWiresEverything() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        assertGt(SAFE7579.code.length, 0, "Safe7579 at its canonical address");

        assertEq(MortiseSetup(d.setup).ROOT_VALIDATOR(), d.rootValidator, "setup validator");
        assertEq(MortiseSetup(d.setup).GATE(), d.gate, "setup gate");
        assertEq(MortiseFactory(d.factory).SETUP(), d.setup, "factory setup");
        assertEq(MortiseSubVaults(d.subVaults).GATE(), d.gate, "sub-vaults gate");
        MortiseChildSetup child = MortiseChildSetup(MortiseSubVaults(d.subVaults).CHILD_SETUP());
        assertEq(child.GATE(), d.gate, "child setup gate");
        assertEq(child.SUB_VAULTS(), d.subVaults, "child setup sub-vaults");
        assertEq(address(MortiseSigner(d.signer).ROOT_VALIDATOR()), d.rootValidator, "signer validator");
        MortiseTimelock timelock = MortiseTimelock(d.timelock);
        assertEq(timelock.GATE(), d.gate, "timelock gate");
        assertEq(timelock.ROOT_VALIDATOR(), d.rootValidator, "timelock validator");
        assertEq(timelock.SUB_VAULTS(), d.subVaults, "timelock sub-vaults");
        assertEq(timelock.SIGNER(), d.signer, "timelock signer");
        assertEq(PonsV2Adapter(d.pons).TRADER(), d.ponsTrader, "pons trader");

        address[11] memory gated = [
            d.uniswapV3,
            d.uniswapV3Liquidity,
            d.uniswapV4,
            d.uniswapV4Liquidity,
            d.pons,
            d.flap,
            d.erc4626,
            d.transfer,
            d.across,
            d.familyTransfer,
            d.router
        ];
        for (uint256 i; i < gated.length; ++i) {
            assertEq(IGateOf(gated[i]).GATE(), d.gate, "adapter gate");
        }
        assertEq(IGateOf(d.automation).GATE(), d.gate, "automation gate");
        assertEq(IGateOf(d.rebalance).GATE(), d.gate, "rebalance gate");
        assertGt(d.morphoBlue.code.length, 0, "morpho adapter");
        assertGt(d.weth.code.length, 0, "weth adapter");
        assertGt(d.dca.code.length, 0, "dca module");

        address[17] memory gatedLater = [
            d.uniswapV2,
            d.pancakeV3,
            d.pancakeInfinity,
            d.aeroSlipstream,
            d.oneInch,
            d.sushi,
            d.listaLending,
            d.priors,
            d.beefy,
            d.pendle,
            d.aeroLiquidity,
            d.layerZeroOft,
            d.ccip,
            d.morphoBorrow,
            d.x402,
            d.pauseGuard,
            d.compound
        ];
        for (uint256 i; i < gatedLater.length; ++i) {
            assertEq(IGateOf(gatedLater[i]).GATE(), d.gate, "later contract gate");
        }
        assertEq(AaveV3Adapter(d.aaveV3).POOL(), script.KASKAD_POOL(), "aave pool");
        assertEq(LayerZeroOftAdapter(d.layerZeroOft).OFT(), script.USDG_OFT(), "usdg oft");
        assertEq(MortiseX402Escrow(d.x402Escrow).TOKEN(), script.USDG(), "escrow token");
        assertEq(X402Adapter(d.x402).ESCROW(), d.x402Escrow, "x402 escrow");
        assertGt(d.lighter.code.length, 0, "lighter adapter");
        assertGt(d.erc8004.code.length, 0, "erc-8004 adapter");

        MortiseDepositRouter router = MortiseDepositRouter(d.router);
        assertEq(router.owner(), owner, "router owner");
        assertEq(router.feeRecipient(), treasury, "fee recipient");
        assertEq(router.feeBps(), 10, "10 bps");
        assertEq(router.capUsd(), 10_000e18, "$10,000 per vault");
        assertGt(router.valueOf(address(0), 1 ether), 0, "ETH is priced");

        // The deployed factory makes a working vault with the Gate installed, which says so.
        bytes memory root = Roots.ecdsa(makeAddr("root"));
        vm.expectEmit(d.gate);
        emit MortiseGate.Installed(MortiseFactory(d.factory).predictVault(root, 1), 1);
        address vault = MortiseFactory(d.factory).createVault(root, 1);
        assertTrue(MortiseGate(d.gate).installed(vault), "gate installed");
    }

    /// @dev Found in review: without Safe7579, Safe.setup's calls into it succeed doing nothing, leaving a vault
    /// that no one can ever set up. The setup now refuses, so creation fails instead.
    function test_RevertWhen_VaultCreatedBeforeSafe7579() public {
        vm.etch(SAFE7579, "");
        MortiseGate gate = new MortiseGate();
        MortiseRootValidator validator = new MortiseRootValidator();
        MortiseFactory factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        bytes memory root = Roots.ecdsa(makeAddr("root"));
        vm.expectRevert();
        factory.createVault(root, 1);
        assertEq(factory.predictVault(root, 1).code.length, 0, "no vault left behind");
        MortiseSubVaults subVaults = new MortiseSubVaults(address(gate));
        address parent = makeAddr("parent");
        vm.expectRevert();
        subVaults.createSubVault(parent, 1);
        assertEq(subVaults.predictSubVault(parent, 1).code.length, 0, "no sub-vault left behind");
    }

    /// @dev A vault created straight through the Safe proxy factory is still genuine: the factory marks it and
    /// logs it the first time it is named, and only once.
    function test_FactoryMarksVaultsCreatedElsewhere() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        MortiseFactory factory = MortiseFactory(d.factory);
        bytes memory root = Roots.ecdsa(makeAddr("root"));
        address[] memory owners = new address[](1);
        owners[0] = factory.SEALED_OWNER();
        bytes memory initializer = abi.encodeCall(
            ISafe.setup,
            (
                owners,
                1,
                d.setup,
                abi.encodeCall(MortiseSetup.setup, (root)),
                SAFE7579,
                address(0),
                0,
                payable(address(0))
            )
        );
        address direct = ISafeProxyFactory(SAFE_PROXY_FACTORY).createProxyWithNonce(SAFE_L2_SINGLETON, initializer, 7);
        assertEq(direct, factory.predictVault(root, 7), "same address as the factory's");
        assertFalse(factory.isVault(direct), "not seen yet");

        vm.expectEmit(address(factory));
        emit MortiseFactory.VaultCreated(direct, 7);
        assertEq(factory.createVault(root, 7), direct, "found");
        assertTrue(factory.isVault(direct), "marked");
        vm.recordLogs();
        factory.createVault(root, 7);
        assertEq(vm.getRecordedLogs().length, 0, "logged once");
    }

    /// @dev On mainnet the contracts of the first deployment are live: a new run must find every one of them at the
    /// address in deployments/4663.json and deploy only what was added since. A CREATE2 address commits to the salt
    /// and the initcode, so the same address means the same code.
    function test_LiveContractsKeepTheirAddresses() public {
        string memory json = vm.readFile("deployments/4663.json");
        string[24] memory keys = [
            "rootValidator",
            "gate",
            "setup",
            "factory",
            "subVaults",
            "signer",
            "timelock",
            "router",
            "uniswapV3",
            "uniswapV3Liquidity",
            "uniswapV4",
            "uniswapV4Liquidity",
            "ponsTrader",
            "pons",
            "flap",
            "morphoBlue",
            "erc4626",
            "transfer",
            "weth",
            "across",
            "familyTransfer",
            "dca",
            "automation",
            "rebalance"
        ];
        address routerOwner = vm.parseJsonAddress(json, ".routerOwner");
        address feeRecipient = vm.parseJsonAddress(json, ".feeRecipient");
        for (uint256 i; i < keys.length; ++i) {
            assertGt(vm.parseJsonAddress(json, string.concat(".contracts.", keys[i])).code.length, 0, keys[i]);
        }
        MortiseDeploy.Deployment memory d = script.deploy(routerOwner, feeRecipient);
        address[24] memory first = [
            d.rootValidator,
            d.gate,
            d.setup,
            d.factory,
            d.subVaults,
            d.signer,
            d.timelock,
            d.router,
            d.uniswapV3,
            d.uniswapV3Liquidity,
            d.uniswapV4,
            d.uniswapV4Liquidity,
            d.ponsTrader,
            d.pons,
            d.flap,
            d.morphoBlue,
            d.erc4626,
            d.transfer,
            d.weth,
            d.across,
            d.familyTransfer,
            d.dca,
            d.automation,
            d.rebalance
        ];
        for (uint256 i; i < keys.length; ++i) {
            assertEq(first[i], vm.parseJsonAddress(json, string.concat(".contracts.", keys[i])), keys[i]);
        }
        assertGt(d.compound.code.length, 0, "the new contracts deployed");
    }

    function test_SecondRunChangesNothing() public {
        MortiseDeploy.Deployment memory first = script.deploy(owner, treasury);
        // Another sender gets the same addresses: they depend on code, arguments and salt only.
        MortiseDeploy other = new MortiseDeploy();
        MortiseDeploy.Deployment memory second = other.deploy(owner, treasury);
        assertEq(keccak256(abi.encode(first)), keccak256(abi.encode(second)), "same addresses");
    }
}
