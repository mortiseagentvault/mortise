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
import {X402PayerAdapter} from "../src/adapters/X402PayerAdapter.sol";
import {MortiseCallAdapter, MortiseCallAdapterFactory, CallSpec} from "../src/adapters/MortiseCallAdapter.sol";
import {MortiseCallAdapterV2, MortiseCallAdapterFactoryV2} from "../src/adapters/MortiseCallAdapterV2.sol";
import {OneInchAdapterV2} from "../src/adapters/OneInchAdapterV2.sol";
import {MortiseX402Escrow} from "../src/MortiseX402Escrow.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseQuantumCheck} from "../src/MortiseQuantumCheck.sol";
import {MortiseQuantumAgentFactory} from "../src/MortiseQuantumAgent.sol";
import {MortiseGasTanks} from "../src/MortiseGasTanks.sol";
import {MortiseFeeSplitter} from "../src/MortiseFeeSplitter.sol";
import {MortiseBuybackBurner} from "../src/MortiseBuybackBurner.sol";
import {MortiseAgentLeaseFactory} from "../src/MortiseAgentLease.sol";
import {MortiseAgentLeaseFactoryV2} from "../src/MortiseAgentLeaseV2.sol";
import {MortiseExitTanks} from "../src/MortiseExitTanks.sol";
import {MortiseCosignedAgentFactory} from "../src/MortiseCosignedAgent.sol";
import {MortiseRestoreCounter} from "../src/MortiseRestoreCounter.sol";
import {SlhDsaVerifier} from "../src/SlhDsaVerifier.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {MortiseQuantumCheckV2} from "../src/MortiseQuantumCheckV2.sol";
import {MortiseDeploy} from "../script/MortiseDeploy.s.sol";
import {BellwetherLadder} from "../src/BellwetherLadder.sol";
import {BellwetherGuard} from "../src/BellwetherGuard.sol";
import {CreatorFeeSplitter} from "../src/CreatorFeeSplitter.sol";
import {Roots} from "./Roots.sol";

interface IGateOf {
    function GATE() external view returns (address);
}

/// @notice The deployment script on a Robinhood Chain fork: every contract at its predicted address and wired to
/// the others, Safe7579 at its canonical address, a vault created through the deployed factory, and a second run
/// that changes nothing.
contract MortiseDeployForkTest is Test {
    // The live burner and splitter were deployed to the operator wallet, which handed them over, in two steps, to a
    // vault born on the first lock, and that vault handed them, in two steps, to this one, born on Lock v2 with HSS
    // and SLH-DSA. Here the burner is the live one; the splitter is a new one tied to this test's router.
    address internal constant ADMIN_VAULT = 0xf2c7a012FC08f1643B238D3B26FbE3EA7F5dA50C;
    // The first admin vault, still locked on the first lock.
    address internal constant FIRST_LOCK_VAULT = 0x9bdCCA0aF92c41f539D1EB75B9534cdAcE5248B4;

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

        // The quantum lock, the signer and timelock it deployed, and the existing Setup and Factory code wired to it.
        assertEq(MortiseSetup(d.quantumSetup).ROOT_VALIDATOR(), d.quantumLock, "quantum setup lock");
        assertEq(MortiseSetup(d.quantumSetup).GATE(), d.gate, "quantum setup gate");
        assertEq(MortiseFactory(d.quantumFactory).SETUP(), d.quantumSetup, "quantum factory setup");
        assertEq(address(MortiseSigner(d.quantumSigner).ROOT_VALIDATOR()), d.quantumLock, "quantum signer lock");
        assertEq(MortiseQuantumLock(d.quantumLock).GATE(), d.gate, "lock gate");
        assertEq(MortiseQuantumLock(d.quantumLock).SUB_VAULTS(), d.subVaults, "lock sub-vaults");
        assertEq(MortiseQuantumLock(d.quantumLock).TIMELOCK(), d.quantumTimelock, "lock timelock");
        MortiseTimelock quantumTimelock = MortiseTimelock(d.quantumTimelock);
        assertEq(quantumTimelock.GATE(), d.gate, "quantum timelock gate");
        assertEq(quantumTimelock.ROOT_VALIDATOR(), d.quantumLock, "quantum timelock lock");
        assertEq(quantumTimelock.SUB_VAULTS(), d.subVaults, "quantum timelock sub-vaults");
        assertEq(quantumTimelock.SIGNER(), d.quantumSigner, "quantum timelock signer");
        MortiseQuantumCheck check = MortiseQuantumCheck(d.quantumCheck);
        assertEq(check.LOCK(), d.quantumLock, "check lock");
        assertEq(check.SIGNER(), d.quantumSigner, "check signer");
        assertEq(check.GATE(), d.gate, "check gate");
        assertEq(check.SUB_VAULTS(), d.subVaults, "check sub-vaults");
        assertEq(check.FACTORY(), d.quantumFactory, "check factory");
        assertEq(MortiseQuantumAgentFactory(d.quantumAgents).GATE(), d.gate, "agent factory gate");
        assertEq(MortiseQuantumLock(d.quantumLock).HSS_SIGNATURE_BYTES(), 5076, "lock parameters");
        assertFalse(check.isLocked(vault), "an ECDSA vault is not locked");

        // The gas tanks, wired to both root validators and both timelocks.
        MortiseGasTanks tanks = MortiseGasTanks(d.gasTanks);
        assertEq(tanks.GATE(), d.gate, "tanks gate");
        assertEq(tanks.ROOT_VALIDATOR(), d.rootValidator, "tanks validator");
        assertEq(tanks.QUANTUM_LOCK(), d.quantumLock, "tanks lock");
        assertEq(tanks.TIMELOCK(), d.timelock, "tanks timelock");
        assertEq(tanks.QUANTUM_TIMELOCK(), d.quantumTimelock, "tanks quantum timelock");

        // The buyback burner on the MORTISE pool, and the fee splitter that prices fees with this router.
        MortiseBuybackBurner burner = MortiseBuybackBurner(payable(d.burner));
        assertEq(address(burner.POOL_MANAGER()), script.POOL_MANAGER(), "burner pool manager");
        assertEq(burner.MORTISE(), script.MORTISE(), "burner token");
        assertEq(burner.HOOKS(), script.PONS_HOOK(), "burner hook");
        assertEq(burner.FEE(), 0, "burner pool fee");
        assertEq(burner.TICK_SPACING(), 200, "burner tick spacing");
        assertEq(burner.owner(), ADMIN_VAULT, "burner owner");
        assertEq(burner.pendingOwner(), address(0), "burner handover done");
        MortiseFeeSplitter splitter = MortiseFeeSplitter(payable(d.feeSplitter));
        assertEq(address(splitter.POOL_MANAGER()), script.POOL_MANAGER(), "splitter pool manager");
        assertEq(address(splitter.ROUTER()), d.router, "splitter router");
        assertEq(splitter.BURNER(), d.burner, "splitter burner");
        assertEq(splitter.RESEARCH(), script.RESEARCH_VAULT(), "splitter research vault");
        assertEq(splitter.MORTISE(), script.MORTISE(), "splitter token");
        assertEq(splitter.PONS_HOOK(), script.PONS_HOOK(), "splitter hook");
        assertEq(splitter.owner(), script.FEE_OWNER(), "splitter owner");
        MortiseFeeSplitter liveSplitter = MortiseFeeSplitter(
            payable(vm.parseJsonAddress(vm.readFile("deployments/4663.json"), ".contracts.feeSplitter"))
        );
        assertEq(liveSplitter.owner(), ADMIN_VAULT, "live splitter owner");
        assertEq(liveSplitter.pendingOwner(), address(0), "live splitter handover done");
        assertTrue(MortiseQuantumCheckV2(d.lockV2Check).isLocked(ADMIN_VAULT), "the owner is a locked vault");
    }

    /// @dev Stage 11: agent leases, exit tanks, co-signed quantum agents and the restore counter, wired to the
    /// contracts already live.
    function test_DeploysStage11Wired() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        assertEq(MortiseAgentLeaseFactory(d.agentLeases).GATE(), d.gate, "lease factory gate");
        MortiseExitTanks exitTanks = MortiseExitTanks(d.exitTanks);
        assertEq(exitTanks.GATE(), d.gate, "exit tanks gate");
        assertEq(exitTanks.SUB_VAULTS(), d.subVaults, "exit tanks sub-vaults");
        assertEq(exitTanks.ROOT_VALIDATOR(), d.rootValidator, "exit tanks validator");
        assertEq(exitTanks.QUANTUM_LOCK(), d.quantumLock, "exit tanks lock");
        assertEq(exitTanks.TIMELOCK(), d.timelock, "exit tanks timelock");
        assertEq(exitTanks.QUANTUM_TIMELOCK(), d.quantumTimelock, "exit tanks quantum timelock");
        assertEq(exitTanks.GAS_TANKS(), d.gasTanks, "exit tanks gas tanks");
        assertEq(exitTanks.PAUSE_GUARD(), d.pauseGuard, "exit tanks pause guard");
        assertEq(MortiseCosignedAgentFactory(d.cosignedAgents).GATE(), d.gate, "co-signed agent factory gate");
        assertEq(
            MortiseRestoreCounter(d.restoreCounter).STEP_TAG(), keccak256("mortise/restore/step/v1"), "restore counter"
        );
    }

    /// @dev Lock v2 next to the first lock: its verifier, Setup, Factory, check and tanks, a vault born on it, and the
    /// first admin vault (first lock) accepted as its guardian through the first check.
    function test_DeploysLockV2Wired() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        assertEq(SlhDsaVerifier(d.slhDsa128s).SIGNATURE_BYTES(), 7856, "SLH-DSA-SHA2-128s");
        MortiseQuantumLockV2 lockV2 = MortiseQuantumLockV2(d.lockV2);
        assertEq(lockV2.GATE(), d.gate, "lock v2 gate");
        assertEq(lockV2.SUB_VAULTS(), d.subVaults, "lock v2 sub-vaults");
        assertEq(address(MortiseSigner(d.lockV2Signer).ROOT_VALIDATOR()), d.lockV2, "lock v2 signer");
        assertEq(MortiseSetup(d.lockV2Setup).ROOT_VALIDATOR(), d.lockV2, "lock v2 setup");
        assertEq(MortiseFactory(d.lockV2Factory).SETUP(), d.lockV2Setup, "lock v2 factory");
        MortiseQuantumCheckV2 check = MortiseQuantumCheckV2(d.lockV2Check);
        assertEq(check.FIRST_CHECK(), d.quantumCheck, "first check");
        assertTrue(check.isApprovedVerifier(d.slhDsa128s.codehash), "verifier approved");
        MortiseGasTanks gasTanks = MortiseGasTanks(d.gasTanksV2);
        assertEq(gasTanks.QUANTUM_LOCK(), d.lockV2, "gas tanks lock");
        assertEq(gasTanks.QUANTUM_TIMELOCK(), d.lockV2Timelock, "gas tanks timelock");
        MortiseExitTanks exitTanks = MortiseExitTanks(d.exitTanksV2);
        assertEq(exitTanks.QUANTUM_LOCK(), d.lockV2, "exit tanks lock");
        assertEq(exitTanks.QUANTUM_TIMELOCK(), d.lockV2Timelock, "exit tanks timelock");
        assertEq(exitTanks.GAS_TANKS(), d.gasTanksV2, "exit tanks gas tanks");
        assertEq(exitTanks.PAUSE_GUARD(), d.pauseGuard, "exit tanks pause guard");

        MortiseQuantumLockV2.Member[] memory members = new MortiseQuantumLockV2.Member[](1);
        members[0] = MortiseQuantumLockV2.Member(MortiseQuantumLockV2.KeyType.Ecdsa, owner, bytes32(0), bytes32(0));
        MortiseQuantumLockV2.PqKeys memory pq =
            MortiseQuantumLockV2.PqKeys(bytes16(0), bytes32(0), d.slhDsa128s, keccak256("slh public key"));
        address vault = MortiseFactory(d.lockV2Factory).createVault(abi.encode(members, uint256(1), pq), 1);
        assertTrue(check.isLocked(vault), "born locked on lock v2");

        assertTrue(MortiseQuantumCheck(d.quantumCheck).isLocked(FIRST_LOCK_VAULT), "the first admin vault, first lock");
        address[] memory guardians = new address[](1);
        guardians[0] = FIRST_LOCK_VAULT;
        vm.prank(vault);
        lockV2.setGuardians(guardians, 1, 7 days);
        assertTrue(check.isLocked(vault), "guarded by a first-lock vault");
    }

    /// @dev Bellwether: the splitter pays the ladder and the launch wallet and moves only the MORTISE recipient role;
    /// the guard reads the ladder and pauses through the deployed pause guard; the ladder's own checks of its 44
    /// curves ran in its constructor.
    function test_DeploysBellwetherWired() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        assertGt(d.bellwetherLadder.code.length, 0, "ladder");
        CreatorFeeSplitter splitter = CreatorFeeSplitter(payable(d.creatorFeeSplitter));
        assertEq(splitter.POT(), d.bellwetherLadder, "splitter pot");
        assertEq(splitter.LAUNCH(), script.LAUNCH_WALLET(), "splitter launch wallet");
        assertEq(splitter.TOKEN(), script.MORTISE(), "splitter token");
        assertEq(address(splitter.ESCROW()), script.PONS_FEE_ESCROW(), "splitter escrow");
        assertEq(address(splitter.FACTORY()), script.PONS_LAUNCH_FACTORY(), "splitter factory");
        BellwetherGuard guard = BellwetherGuard(d.bellwetherGuard);
        assertEq(address(guard.LADDER()), d.bellwetherLadder, "guard ladder");
        assertEq(address(guard.PAUSE_GUARD()), d.pauseGuard, "guard pause guard");
        assertEq(BellwetherLadder(payable(d.bellwetherLadder)).signal(), 0, "no signal");
    }

    /// @dev The one-time payer adapter reads the deployed Gate and pays in USDG, with one call shape: a USDG transfer.
    function test_DeploysX402PayerWired() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        X402PayerAdapter payer = X402PayerAdapter(d.x402Payer);
        // The live Gate keeps its address, so the adapter lands where the SDK names it.
        assertEq(d.x402Payer, 0x5560b2792462523aa8574E896437Da5EbEd20A1C, "the SDK's address");
        assertEq(payer.GATE(), d.gate, "payer gate");
        assertEq(payer.TOKEN(), script.USDG(), "payer token");
        assertEq(payer.rules().length, 1, "one rule");
        assertEq(payer.rules()[0].target, script.USDG(), "rule target");
    }

    /// @dev The call adapter factory reads the deployed Gate, and every adapter it creates holds that Gate.
    function test_DeploysCallAdapterFactoryWired() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        MortiseCallAdapterFactory adapters = MortiseCallAdapterFactory(d.callAdapters);
        // The live Gate keeps its address, so the factory lands at the same address on every run.
        assertEq(d.callAdapters, 0x10cB6863B1D882076eA14D936500e9308074F5f5, "the factory's address");
        assertEq(adapters.GATE(), d.gate, "factory gate");
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0].target = script.USDG();
        specs[0].selector = bytes4(keccak256("decimals()"));
        address predicted = adapters.predict(specs, new address[](0), bytes32("deploy test"));
        address adapter = adapters.create(specs, new address[](0), bytes32("deploy test"));
        assertEq(adapter, predicted, "created where predicted");
        assertTrue(adapters.isAdapter(adapter), "marked as the factory's");
        assertEq(MortiseCallAdapter(adapter).GATE(), d.gate, "adapter gate");
    }

    /// @dev From the internal review of 11 Dec 2026: the second 1inch adapter, lease factory and call adapter
    /// factory, wired to the Gate, with every contract deployed before the call adapter factory reserved but the
    /// buyback burner and the fee splitter, whose keeper calls a vault that owns them may run through an adapter.
    function test_DeploysReviewFixesWired() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        assertEq(OneInchAdapterV2(d.oneInchV2).GATE(), d.gate, "1inch gate");
        assertGt(OneInchAdapterV2(d.oneInchV2).ROUTER().code.length, 0, "1inch router live");
        assertEq(MortiseAgentLeaseFactoryV2(d.agentLeasesV2).GATE(), d.gate, "lease factory gate");

        MortiseCallAdapterFactoryV2 adapters = MortiseCallAdapterFactoryV2(d.callAdaptersV2);
        assertEq(adapters.GATE(), d.gate, "call adapter factory gate");
        address[] memory reserved = adapters.reservedTargets();
        bytes memory fields = abi.encode(d);
        uint256 n = fields.length / 32;
        // The check deployed after the factory is not on the list either.
        assertEq(
            reserved.length, n - 4, "every field but the burner, the fee splitter, the factory and the later check"
        );
        uint256 k;
        for (uint256 i; i < n - 2; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(fields, 32), mul(i, 32)))
            }
            address a = address(uint160(uint256(word)));
            assertTrue(a != address(0), "every field is set");
            if (a == d.burner || a == d.feeSplitter) {
                assertFalse(adapters.isReserved(a), "left out on purpose");
                continue;
            }
            assertEq(reserved[k++], a, "in field order");
            assertTrue(adapters.isReserved(a), "marked reserved");
        }
        assertEq(k, reserved.length, "nothing else listed");
        assertEq(reserved[k - 1], d.agentLeasesV2, "the last one is the new lease factory");
        assertTrue(adapters.isReserved(d.router), "the deposit router stays reserved");
        assertFalse(adapters.isReserved(d.callAdaptersV2), "the factory itself is not listed");

        CallSpec[] memory specs = new CallSpec[](1);
        specs[0].target = script.USDG();
        specs[0].selector = bytes4(keccak256("decimals()"));
        address adapter = adapters.create(specs, new address[](0), bytes32("deploy test"));
        assertTrue(adapters.isAdapter(adapter), "marked as the factory's");
        assertEq(MortiseCallAdapterV2(adapter).GATE(), d.gate, "adapter gate");

        // A keeper of the burner: the owner-only buyback can be listed, the ownership handover cannot.
        specs[0].target = d.burner;
        specs[0].selector = MortiseBuybackBurner.buyAndBurn.selector;
        specs[0].words = 2;
        address keeper = adapters.create(specs, new address[](0), bytes32("burner keeper"));
        assertTrue(adapters.isAdapter(keeper), "burner keeper created");
        specs[0].selector = MortiseBuybackBurner.transferOwnership.selector;
        specs[0].words = 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseCallAdapterV2.RefusedSelector.selector, MortiseBuybackBurner.transferOwnership.selector
            )
        );
        adapters.create(specs, new address[](0), bytes32("burner keeper"));
        specs[0].words = 0;
        specs[0].selector = bytes4(keccak256("decimals()"));

        // Instances made for one vault by the live factories: a lease naming the Gate, and tanks whose factory is
        // reserved.
        address probe = makeAddr("probe vault");
        address lease = MortiseAgentLeaseFactory(d.agentLeases)
            .create(probe, makeAddr("operator"), 1, 1 days, 7 days, keccak256("anchor"), 0);
        address[6] memory refused = [
            d.gate,
            d.x402Escrow,
            d.oneInchV2,
            lease,
            MortiseGasTanks(d.gasTanksV2).createTank(probe),
            MortiseExitTanks(d.exitTanksV2).createTank(probe)
        ];
        for (uint256 i; i < refused.length; ++i) {
            specs[0].target = refused[i];
            vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapterV2.ReservedTarget.selector, refused[i]));
            adapters.create(specs, new address[](0), bytes32("deploy test"));
        }
    }

    /// @dev GHSA-mwjf-q7mj-v92q: Lock v2's check again without the first check. A guardian counts only when this
    /// check reports it locked, so only a Lock v2 vault, whose Gate refuses Lock v2 as a target, can guard one.
    function test_DeploysCheckFixWired() public {
        MortiseDeploy.Deployment memory d = script.deploy(owner, treasury);
        MortiseQuantumCheckV2 check = MortiseQuantumCheckV2(d.lockV2CheckV2);
        MortiseQuantumCheckV2 old = MortiseQuantumCheckV2(d.lockV2Check);
        assertEq(check.FIRST_CHECK(), address(0), "no first check");
        assertEq(check.LOCK(), d.lockV2, "lock");
        assertEq(check.FACTORY(), d.lockV2Factory, "factory");
        assertEq(check.GATE(), d.gate, "gate");
        assertEq(check.SUB_VAULTS(), d.subVaults, "sub-vaults");
        assertEq(check.SIGNER(), d.lockV2Signer, "signer");
        assertTrue(check.isApprovedVerifier(d.slhDsa128s.codehash), "verifier approved");
        assertEq(old.FIRST_CHECK(), d.quantumCheck, "the first instance reads the first check");
        assertTrue(check.isLocked(ADMIN_VAULT), "the admin vault, guarded by a Lock v2 vault");

        MortiseQuantumLockV2 lockV2 = MortiseQuantumLockV2(d.lockV2);
        MortiseQuantumLockV2.Member[] memory members = new MortiseQuantumLockV2.Member[](1);
        members[0] = MortiseQuantumLockV2.Member(MortiseQuantumLockV2.KeyType.Ecdsa, owner, bytes32(0), bytes32(0));
        MortiseQuantumLockV2.PqKeys memory pq =
            MortiseQuantumLockV2.PqKeys(bytes16(0), bytes32(0), d.slhDsa128s, keccak256("slh public key"));
        address vault = MortiseFactory(d.lockV2Factory).createVault(abi.encode(members, uint256(1), pq), 2);
        pq.keyHash = keccak256("guardian slh public key");
        address v2Guardian = MortiseFactory(d.lockV2Factory).createVault(abi.encode(members, uint256(1), pq), 3);
        assertTrue(check.isLocked(vault), "born locked");

        address[] memory guardians = new address[](1);
        guardians[0] = FIRST_LOCK_VAULT;
        vm.prank(vault);
        lockV2.setGuardians(guardians, 1, 7 days);
        assertTrue(old.isLocked(vault), "the first instance counts a first-lock guardian");
        assertFalse(check.isLocked(vault), "this one does not");

        guardians[0] = v2Guardian;
        vm.prank(vault);
        lockV2.setGuardians(guardians, 1, 7 days);
        assertTrue(check.isLocked(vault), "a Lock v2 guardian counts");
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
        // Every live contract, in the order of the Deployment struct.
        string[77] memory keys = [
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
            "rebalance",
            "uniswapV2",
            "pancakeV3",
            "pancakeInfinity",
            "aeroSlipstream",
            "oneInch",
            "sushi",
            "listaLending",
            "aaveV3",
            "priors",
            "beefy",
            "pendle",
            "aeroLiquidity",
            "lighter",
            "layerZeroOft",
            "ccip",
            "morphoBorrow",
            "erc8004",
            "x402Escrow",
            "x402",
            "pauseGuard",
            "compound",
            "quantumLock",
            "quantumSetup",
            "quantumFactory",
            "quantumSigner",
            "quantumTimelock",
            "quantumCheck",
            "quantumAgents",
            "gasTanks",
            "burner",
            "feeSplitter",
            "agentLeases",
            "exitTanks",
            "cosignedAgents",
            "restoreCounter",
            "slhDsa128s",
            "lockV2",
            "lockV2Setup",
            "lockV2Factory",
            "lockV2Signer",
            "lockV2Timelock",
            "lockV2Check",
            "gasTanksV2",
            "exitTanksV2",
            "bellwetherLadder",
            "creatorFeeSplitter",
            "bellwetherGuard",
            "x402Payer",
            "callAdapters",
            "oneInchV2",
            "agentLeasesV2",
            "callAdaptersV2",
            "lockV2CheckV2"
        ];
        assertEq(vm.parseJsonKeys(json, ".contracts").length, keys.length, "every live contract listed");
        address routerOwner = vm.parseJsonAddress(json, ".routerOwner");
        address feeRecipient = vm.parseJsonAddress(json, ".feeRecipient");
        for (uint256 i; i < keys.length; ++i) {
            assertGt(vm.parseJsonAddress(json, string.concat(".contracts.", keys[i])).code.length, 0, keys[i]);
        }
        MortiseDeploy.Deployment memory d = script.deploy(routerOwner, feeRecipient);
        bytes memory fields = abi.encode(d);
        for (uint256 i; i < keys.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(fields, 32), mul(i, 32)))
            }
            assertEq(
                address(uint160(uint256(word))),
                vm.parseJsonAddress(json, string.concat(".contracts.", keys[i])),
                keys[i]
            );
        }
    }

    /// @dev Found in review: a fee recipient other than the router's constructor argument would deploy a second
    /// router, and a splitter tied to it. The run stops before anything is broadcast.
    function test_RunStopsBeforeASecondRouter() public {
        string memory json = vm.readFile("deployments/4663.json");
        vm.setEnv("MORTISE_ROUTER_OWNER", vm.toString(vm.parseJsonAddress(json, ".routerOwner")));
        vm.setEnv("MORTISE_FEE_RECIPIENT", vm.toString(treasury));
        vm.expectPartialRevert(MortiseDeploy.RouterNotLive.selector);
        script.run();
    }

    function test_SecondRunChangesNothing() public {
        MortiseDeploy.Deployment memory first = script.deploy(owner, treasury);
        // Another sender gets the same addresses: they depend on code, arguments and salt only.
        MortiseDeploy other = new MortiseDeploy();
        MortiseDeploy.Deployment memory second = other.deploy(owner, treasury);
        assertEq(keccak256(abi.encode(first)), keccak256(abi.encode(second)), "same addresses");
    }
}
