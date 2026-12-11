// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseDepositRouter} from "../src/MortiseDepositRouter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {UniswapV3LiquidityAdapter} from "../src/adapters/UniswapV3LiquidityAdapter.sol";
import {UniswapV4Adapter} from "../src/adapters/UniswapV4Adapter.sol";
import {UniswapV4LiquidityAdapter} from "../src/adapters/UniswapV4LiquidityAdapter.sol";
import {PonsV2Adapter, PonsV2Trader} from "../src/adapters/PonsV2Adapter.sol";
import {FlapAdapter} from "../src/adapters/FlapAdapter.sol";
import {MorphoBlueAdapter} from "../src/adapters/MorphoBlueAdapter.sol";
import {Erc4626Adapter} from "../src/adapters/Erc4626Adapter.sol";
import {TransferAdapter} from "../src/adapters/TransferAdapter.sol";
import {WethAdapter} from "../src/adapters/WethAdapter.sol";
import {AcrossAdapter} from "../src/adapters/AcrossAdapter.sol";
import {FamilyTransferAdapter} from "../src/adapters/FamilyTransferAdapter.sol";
import {DcaModule} from "../src/modules/DcaModule.sol";
import {AutomationModule} from "../src/modules/AutomationModule.sol";
import {RebalanceModule} from "../src/modules/RebalanceModule.sol";
import {CompoundModule} from "../src/modules/CompoundModule.sol";
import {MortisePauseGuard} from "../src/MortisePauseGuard.sol";
import {BellwetherLadder} from "../src/BellwetherLadder.sol";
import {BellwetherGuard} from "../src/BellwetherGuard.sol";
import {CreatorFeeSplitter} from "../src/CreatorFeeSplitter.sol";
import {Feed} from "../src/modules/ChainlinkPrice.sol";
import {MortiseX402Escrow} from "../src/MortiseX402Escrow.sol";
import {UniswapV2Adapter} from "../src/adapters/UniswapV2Adapter.sol";
import {PancakeV3Adapter} from "../src/adapters/PancakeV3Adapter.sol";
import {PancakeInfinityAdapter} from "../src/adapters/PancakeInfinityAdapter.sol";
import {AeroSlipstreamAdapter} from "../src/adapters/AeroSlipstreamAdapter.sol";
import {OneInchAdapter} from "../src/adapters/OneInchAdapter.sol";
import {SushiAdapter} from "../src/adapters/SushiAdapter.sol";
import {ListaLendingAdapter} from "../src/adapters/ListaLendingAdapter.sol";
import {AaveV3Adapter} from "../src/adapters/AaveV3Adapter.sol";
import {PriorsAdapter} from "../src/adapters/PriorsAdapter.sol";
import {BeefyAdapter} from "../src/adapters/BeefyAdapter.sol";
import {PendleAdapter} from "../src/adapters/PendleAdapter.sol";
import {AeroLiquidityAdapter} from "../src/adapters/AeroLiquidityAdapter.sol";
import {LighterAdapter} from "../src/adapters/LighterAdapter.sol";
import {LayerZeroOftAdapter} from "../src/adapters/LayerZeroOftAdapter.sol";
import {CcipAdapter} from "../src/adapters/CcipAdapter.sol";
import {MorphoBorrowAdapter} from "../src/adapters/MorphoBorrowAdapter.sol";
import {Erc8004Adapter} from "../src/adapters/Erc8004Adapter.sol";
import {X402Adapter} from "../src/adapters/X402Adapter.sol";
import {X402PayerAdapter} from "../src/adapters/X402PayerAdapter.sol";
import {MortiseCallAdapterFactory} from "../src/adapters/MortiseCallAdapter.sol";
import {MortiseCallAdapterFactoryV2} from "../src/adapters/MortiseCallAdapterV2.sol";
import {OneInchAdapterV2} from "../src/adapters/OneInchAdapterV2.sol";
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
import {Feeds} from "./Feeds.sol";

/// @title MortiseDeploy
/// @notice Deploys Safe7579 v2.0.0 and every Mortise contract on Robinhood Chain through the Safe singleton
/// factory. Each address depends only on the code, its constructor arguments and the salt, not on who sends the
/// transactions, and a contract that already exists is skipped, so a run that stops halfway can be repeated.
/// @dev From the repository root: forge script script/MortiseDeploy.s.sol --rpc-url <url> --broadcast, with
/// MORTISE_ROUTER_OWNER and MORTISE_FEE_RECIPIENT set; both are part of the router's address. The router starts
/// with a 10 bps fee and a $10,000 limit per vault. Contracts added later get their own addresses, so a run on a
/// chain where Mortise is already deployed deploys only them.
contract MortiseDeploy is Script {
    address public constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    /// @notice The salt of the official Safe7579 v2.0.0 deployment, which gives its canonical address.
    bytes32 public constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    bytes32 public constant SALT = keccak256("mortise.v1");
    uint256 public constant FEE_BPS = 10;
    uint256 public constant CAP_USD = 10_000e18;
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address public constant USDG_OFT = 0x0d54755f5106BfdB43f7a35f5D49a23F940628d1;
    address public constant KASKAD_POOL = 0x91D1D9294a5e735746FA3e68BF88286cA6c485d5;
    address public constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    /// @notice $MORTISE and the Pons hook of its Uniswap v4 pool (ETH/MORTISE, fee 0, tick spacing 200).
    address public constant MORTISE = 0x616a037Cc0fC9B32DC039112D9c8876045abbCd0;
    address public constant PONS_HOOK = 0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc;
    uint24 public constant MORTISE_POOL_FEE = 0;
    int24 public constant MORTISE_TICK_SPACING = 200;
    /// @notice The operator wallet that runs the weekly buyback and converts fee tokens.
    address public constant FEE_OWNER = 0x3479aD05eA7f405859F0835ACba7016DeEEbBb64;
    /// @notice The born-locked Mortise vault that receives 30% of the deposit fees.
    address public constant RESEARCH_VAULT = 0x3f24f8f94e051f329fCaaA8435C28232003a73bB;
    /// @notice Pons fee escrow and launch factory (proxy), and the wallet that launched MORTISE on Pons.
    address public constant PONS_FEE_ESCROW = 0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C;
    address public constant PONS_LAUNCH_FACTORY = 0x134216dE473810945cD63d6c874e7a5c42E64ced;
    address public constant LAUNCH_WALLET = 0xf8C1Db674C8E436Ab9A496010E3B602f2eB5565b;
    /// @notice Chainlink ETH / USD and the oldest answer the ladder accepts, as the deposit router (Feeds.sol).
    address public constant ETH_USD_FEED = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    uint32 public constant ETH_USD_MAX_AGE = 26 hours;

    struct Deployment {
        address rootValidator;
        address gate;
        address setup;
        address factory;
        address subVaults;
        address signer;
        address timelock;
        address router;
        address uniswapV3;
        address uniswapV3Liquidity;
        address uniswapV4;
        address uniswapV4Liquidity;
        address ponsTrader;
        address pons;
        address flap;
        address morphoBlue;
        address erc4626;
        address transfer;
        address weth;
        address across;
        address familyTransfer;
        address dca;
        address automation;
        address rebalance;
        address uniswapV2;
        address pancakeV3;
        address pancakeInfinity;
        address aeroSlipstream;
        address oneInch;
        address sushi;
        address listaLending;
        address aaveV3;
        address priors;
        address beefy;
        address pendle;
        address aeroLiquidity;
        address lighter;
        address layerZeroOft;
        address ccip;
        address morphoBorrow;
        address erc8004;
        address x402Escrow;
        address x402;
        address pauseGuard;
        address compound;
        address quantumLock;
        address quantumSetup;
        address quantumFactory;
        address quantumSigner;
        address quantumTimelock;
        address quantumCheck;
        address quantumAgents;
        address gasTanks;
        address burner;
        address feeSplitter;
        address agentLeases;
        address exitTanks;
        address cosignedAgents;
        address restoreCounter;
        address slhDsa128s;
        address lockV2;
        address lockV2Setup;
        address lockV2Factory;
        address lockV2Signer;
        address lockV2Timelock;
        address lockV2Check;
        address gasTanksV2;
        address exitTanksV2;
        address bellwetherLadder;
        address creatorFeeSplitter;
        address bellwetherGuard;
        address x402Payer;
        address callAdapters;
        address oneInchV2;
        address agentLeasesV2;
        address callAdaptersV2;
        address lockV2CheckV2;
    }

    error DeployFailed(address expected);
    error WrongSafe7579();
    error WrongChain(uint256 chainId);
    error RouterNotLive(address predicted);

    function run() external returns (Deployment memory d) {
        // Every external address the contracts hold is Robinhood Chain's.
        if (block.chainid != 4663) revert WrongChain(block.chainid);
        address owner = vm.envAddress("MORTISE_ROUTER_OWNER");
        address feeRecipient = vm.envAddress("MORTISE_FEE_RECIPIENT");
        console2.log("router owner", owner);
        console2.log("fee recipient", feeRecipient);
        // The router's address commits to the owner and fee recipient it was deployed with, not the current ones
        // after setFeeRecipient. Other values would deploy a second router, so the run stops before broadcasting.
        address router =
            _predict(SALT, _routerCode(_predict(SALT, type(MortiseGate).creationCode), owner, feeRecipient));
        if (router.code.length == 0) revert RouterNotLive(router);
        vm.startBroadcast();
        d = deploy(owner, feeRecipient);
        vm.stopBroadcast();
    }

    function deploy(address routerOwner, address feeRecipient) public returns (Deployment memory d) {
        _deploySafe7579();
        d.rootValidator = _create2(type(MortiseRootValidator).creationCode);
        d.gate = _create2(type(MortiseGate).creationCode);
        d.setup = _create2(abi.encodePacked(type(MortiseSetup).creationCode, abi.encode(d.rootValidator, d.gate)));
        d.factory = _create2(abi.encodePacked(type(MortiseFactory).creationCode, abi.encode(d.setup)));
        d.subVaults = _create2(abi.encodePacked(type(MortiseSubVaults).creationCode, abi.encode(d.gate)));
        d.signer = _create2(abi.encodePacked(type(MortiseSigner).creationCode, abi.encode(d.rootValidator)));
        d.timelock = _create2(
            abi.encodePacked(
                type(MortiseTimelock).creationCode, abi.encode(d.gate, d.rootValidator, d.subVaults, d.signer)
            )
        );
        d.router = _create2(_routerCode(d.gate, routerOwner, feeRecipient));
        _deployAdapters(d);
        d.dca = _create2(type(DcaModule).creationCode);
        d.automation = _create2(abi.encodePacked(type(AutomationModule).creationCode, abi.encode(d.gate)));
        d.rebalance = _create2(abi.encodePacked(type(RebalanceModule).creationCode, abi.encode(d.gate)));
        _deployVenues(d);
        _deployServices(d);
        _deployQuantum(d);
        d.gasTanks = _create2(
            abi.encodePacked(
                type(MortiseGasTanks).creationCode,
                abi.encode(d.gate, d.rootValidator, d.quantumLock, d.timelock, d.quantumTimelock)
            )
        );
        _deployFees(d);
        _deployStage11(d);
        _deployLockV2(d);
        _deployBellwether(d);
        // x402 for servers that accept only a plain key as the payer.
        d.x402Payer = _create2(abi.encodePacked(type(X402PayerAdapter).creationCode, abi.encode(d.gate, USDG)));
        // Call adapters: a fixed list of functions a protocol's keeper may call, one instance per list.
        d.callAdapters = _create2(abi.encodePacked(type(MortiseCallAdapterFactory).creationCode, abi.encode(d.gate)));
        _deployReviewFixes(d);
        _deployCheckFix(d);
    }

    /// @dev From the external review of 11 Dec 2026 (GHSA-mwjf-q7mj-v92q): Lock v2's check again, counting only
    /// guardians that this check itself reports locked. A first-lock guardian's Gate does not refuse Lock v2 as a target.
    function _deployCheckFix(Deployment memory d) internal {
        bytes32[] memory verifiers = new bytes32[](1);
        verifiers[0] = d.slhDsa128s.codehash;
        d.lockV2CheckV2 = _create2(
            abi.encodePacked(
                type(MortiseQuantumCheckV2).creationCode, abi.encode(d.lockV2, d.lockV2Factory, address(0), verifiers)
            )
        );
    }

    /// @dev From the internal review of 11 Dec 2026: 1inch through swap() only, leases whose trigger also needs the
    /// Gate to name them, and call adapters that refuse the Mortise contracts above as targets.
    function _deployReviewFixes(Deployment memory d) internal {
        d.oneInchV2 = _create2(abi.encodePacked(type(OneInchAdapterV2).creationCode, abi.encode(d.gate)));
        d.agentLeasesV2 = _create2(abi.encodePacked(type(MortiseAgentLeaseFactoryV2).creationCode, abi.encode(d.gate)));
        d.callAdaptersV2 = _create2(
            abi.encodePacked(type(MortiseCallAdapterFactoryV2).creationCode, abi.encode(d.gate, _mortiseContracts(d)))
        );
    }

    /// @dev Every address set in `d` so far, in field order, except the buyback burner and the fee splitter: a vault
    /// that owns them may run their keeper calls through a call adapter, and their ownership handover is refused by
    /// selector. The struct holds only addresses, one word each.
    function _mortiseContracts(Deployment memory d) internal pure returns (address[] memory list) {
        bytes memory fields = abi.encode(d);
        uint256 n = fields.length / 32;
        list = new address[](n);
        uint256 k = 0;
        for (uint256 i; i < n; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(fields, 32), mul(i, 32)))
            }
            address a = address(uint160(uint256(word)));
            if (a != address(0) && a != d.burner && a != d.feeSplitter) list[k++] = a;
        }
        assembly ("memory-safe") {
            mstore(list, k)
        }
    }

    /// @dev Mortise Bellwether: the ladder (its pot), the splitter that becomes the creator fee recipient of MORTISE
    /// on Pons and sends the ladder 10% of each claim, and the guard that vaults name as a watcher in the pause guard.
    function _deployBellwether(Deployment memory d) internal {
        d.bellwetherLadder = _create2(
            abi.encodePacked(
                type(BellwetherLadder).creationCode, abi.encode(Feed(ETH_USD_FEED, ETH_USD_MAX_AGE, address(0)))
            )
        );
        d.creatorFeeSplitter = _create2(
            abi.encodePacked(
                type(CreatorFeeSplitter).creationCode,
                abi.encode(PONS_FEE_ESCROW, PONS_LAUNCH_FACTORY, MORTISE, LAUNCH_WALLET, d.bellwetherLadder)
            )
        );
        d.bellwetherGuard = _create2(
            abi.encodePacked(type(BellwetherGuard).creationCode, abi.encode(d.bellwetherLadder, d.pauseGuard))
        );
    }

    /// @dev Lock v2 with the SLH-DSA-SHA2-128s verifier, its own Setup, Factory and check (which also accepts
    /// guardians locked by the first check), and gas and exit tanks wired to it. Vaults of the first lock keep theirs.
    function _deployLockV2(Deployment memory d) internal {
        d.slhDsa128s = _create2(abi.encodePacked(type(SlhDsaVerifier).creationCode, abi.encode(63, 7, 12, 14, 4, 30)));
        d.lockV2 = _create2(abi.encodePacked(type(MortiseQuantumLockV2).creationCode, abi.encode(d.gate, d.subVaults)));
        d.lockV2Signer = MortiseQuantumLockV2(d.lockV2).SIGNER();
        d.lockV2Timelock = MortiseQuantumLockV2(d.lockV2).TIMELOCK();
        d.lockV2Setup = _create2(abi.encodePacked(type(MortiseSetup).creationCode, abi.encode(d.lockV2, d.gate)));
        d.lockV2Factory = _create2(abi.encodePacked(type(MortiseFactory).creationCode, abi.encode(d.lockV2Setup)));
        bytes32[] memory verifiers = new bytes32[](1);
        verifiers[0] = d.slhDsa128s.codehash;
        d.lockV2Check = _create2(
            abi.encodePacked(
                type(MortiseQuantumCheckV2).creationCode,
                abi.encode(d.lockV2, d.lockV2Factory, d.quantumCheck, verifiers)
            )
        );
        d.gasTanksV2 = _create2(
            abi.encodePacked(
                type(MortiseGasTanks).creationCode,
                abi.encode(d.gate, d.rootValidator, d.lockV2, d.timelock, d.lockV2Timelock)
            )
        );
        d.exitTanksV2 = _create2(
            abi.encodePacked(
                type(MortiseExitTanks).creationCode,
                abi.encode(
                    d.gate,
                    d.subVaults,
                    d.rootValidator,
                    d.lockV2,
                    d.timelock,
                    d.lockV2Timelock,
                    d.gasTanksV2,
                    d.pauseGuard
                )
            )
        );
    }

    /// @dev Agent leases, exit tanks, co-signed quantum agents and the restore counter, wired to the live contracts.
    function _deployStage11(Deployment memory d) internal {
        d.agentLeases = _create2(abi.encodePacked(type(MortiseAgentLeaseFactory).creationCode, abi.encode(d.gate)));
        d.exitTanks = _create2(
            abi.encodePacked(
                type(MortiseExitTanks).creationCode,
                abi.encode(
                    d.gate,
                    d.subVaults,
                    d.rootValidator,
                    d.quantumLock,
                    d.timelock,
                    d.quantumTimelock,
                    d.gasTanks,
                    d.pauseGuard
                )
            )
        );
        d.cosignedAgents =
            _create2(abi.encodePacked(type(MortiseCosignedAgentFactory).creationCode, abi.encode(d.gate)));
        d.restoreCounter = _create2(type(MortiseRestoreCounter).creationCode);
    }

    /// @dev The buyback burner, then the fee splitter that sends it 70% of the deposit fees and the research vault
    /// the rest. The router starts paying the splitter once its owner calls setFeeRecipient.
    function _deployFees(Deployment memory d) internal {
        d.burner = _create2(
            abi.encodePacked(
                type(MortiseBuybackBurner).creationCode,
                abi.encode(POOL_MANAGER, MORTISE, PONS_HOOK, MORTISE_POOL_FEE, MORTISE_TICK_SPACING, FEE_OWNER)
            )
        );
        d.feeSplitter = _create2(
            abi.encodePacked(
                type(MortiseFeeSplitter).creationCode,
                abi.encode(POOL_MANAGER, d.router, d.burner, RESEARCH_VAULT, MORTISE, PONS_HOOK, FEE_OWNER)
            )
        );
    }

    /// @dev The quantum lock, which deploys the signer and timelock that work with it, and the existing Setup and
    /// Factory code deployed again for it, so vaults can be born locked.
    function _deployQuantum(Deployment memory d) internal {
        d.quantumLock =
            _create2(abi.encodePacked(type(MortiseQuantumLock).creationCode, abi.encode(d.gate, d.subVaults)));
        d.quantumSigner = MortiseQuantumLock(d.quantumLock).SIGNER();
        d.quantumTimelock = MortiseQuantumLock(d.quantumLock).TIMELOCK();
        d.quantumSetup = _create2(abi.encodePacked(type(MortiseSetup).creationCode, abi.encode(d.quantumLock, d.gate)));
        d.quantumFactory = _create2(abi.encodePacked(type(MortiseFactory).creationCode, abi.encode(d.quantumSetup)));
        d.quantumCheck = _create2(
            abi.encodePacked(type(MortiseQuantumCheck).creationCode, abi.encode(d.quantumLock, d.quantumFactory))
        );
        d.quantumAgents = _create2(abi.encodePacked(type(MortiseQuantumAgentFactory).creationCode, abi.encode(d.gate)));
    }

    function _deployVenues(Deployment memory d) internal {
        bytes memory gate = abi.encode(d.gate);
        d.uniswapV2 = _create2(abi.encodePacked(type(UniswapV2Adapter).creationCode, gate));
        d.pancakeV3 = _create2(abi.encodePacked(type(PancakeV3Adapter).creationCode, gate));
        d.pancakeInfinity = _create2(abi.encodePacked(type(PancakeInfinityAdapter).creationCode, gate));
        d.aeroSlipstream = _create2(abi.encodePacked(type(AeroSlipstreamAdapter).creationCode, gate));
        d.oneInch = _create2(abi.encodePacked(type(OneInchAdapter).creationCode, gate));
        d.sushi = _create2(abi.encodePacked(type(SushiAdapter).creationCode, gate));
        d.listaLending = _create2(abi.encodePacked(type(ListaLendingAdapter).creationCode, gate));
        d.aaveV3 = _create2(abi.encodePacked(type(AaveV3Adapter).creationCode, abi.encode(KASKAD_POOL)));
        d.priors = _create2(abi.encodePacked(type(PriorsAdapter).creationCode, gate));
        d.beefy = _create2(abi.encodePacked(type(BeefyAdapter).creationCode, gate));
        d.pendle = _create2(abi.encodePacked(type(PendleAdapter).creationCode, gate));
        d.aeroLiquidity = _create2(abi.encodePacked(type(AeroLiquidityAdapter).creationCode, gate));
        d.morphoBorrow = _create2(abi.encodePacked(type(MorphoBorrowAdapter).creationCode, gate));
    }

    function _deployServices(Deployment memory d) internal {
        bytes memory gate = abi.encode(d.gate);
        d.lighter = _create2(type(LighterAdapter).creationCode);
        d.layerZeroOft =
            _create2(abi.encodePacked(type(LayerZeroOftAdapter).creationCode, abi.encode(d.gate, USDG_OFT)));
        d.ccip = _create2(abi.encodePacked(type(CcipAdapter).creationCode, gate));
        d.erc8004 = _create2(type(Erc8004Adapter).creationCode);
        d.x402Escrow = _create2(abi.encodePacked(type(MortiseX402Escrow).creationCode, abi.encode(USDG)));
        d.x402 = _create2(abi.encodePacked(type(X402Adapter).creationCode, abi.encode(d.gate, d.x402Escrow)));
        d.pauseGuard = _create2(abi.encodePacked(type(MortisePauseGuard).creationCode, gate));
        d.compound = _create2(abi.encodePacked(type(CompoundModule).creationCode, gate));
    }

    function _deployAdapters(Deployment memory d) internal {
        bytes memory gate = abi.encode(d.gate);
        d.uniswapV3 = _create2(abi.encodePacked(type(UniswapV3Adapter).creationCode, gate));
        d.uniswapV3Liquidity = _create2(abi.encodePacked(type(UniswapV3LiquidityAdapter).creationCode, gate));
        d.uniswapV4 = _create2(abi.encodePacked(type(UniswapV4Adapter).creationCode, gate));
        d.uniswapV4Liquidity = _create2(abi.encodePacked(type(UniswapV4LiquidityAdapter).creationCode, gate));
        d.ponsTrader = _create2(type(PonsV2Trader).creationCode);
        d.pons = _create2(abi.encodePacked(type(PonsV2Adapter).creationCode, abi.encode(d.gate, d.ponsTrader)));
        d.flap = _create2(abi.encodePacked(type(FlapAdapter).creationCode, gate));
        d.morphoBlue = _create2(type(MorphoBlueAdapter).creationCode);
        d.erc4626 = _create2(abi.encodePacked(type(Erc4626Adapter).creationCode, gate));
        d.transfer = _create2(abi.encodePacked(type(TransferAdapter).creationCode, gate));
        d.weth = _create2(type(WethAdapter).creationCode);
        d.across = _create2(abi.encodePacked(type(AcrossAdapter).creationCode, gate));
        d.familyTransfer = _create2(abi.encodePacked(type(FamilyTransferAdapter).creationCode, gate));
    }

    function _routerCode(address gate, address owner, address feeRecipient) internal pure returns (bytes memory) {
        (address[] memory tokens, MortiseDepositRouter.Feed[] memory feeds) = Feeds.list();
        return abi.encodePacked(
            type(MortiseDepositRouter).creationCode,
            abi.encode(gate, owner, feeRecipient, FEE_BPS, CAP_USD, tokens, feeds)
        );
    }

    /// @dev Safe7579 v2.0.0 from the artifact pinned in lib/safe7579, at its canonical address.
    function _deploySafe7579() internal {
        if (SAFE7579.code.length != 0) return;
        string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
        bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
        if (_predict(SAFE7579_SALT, initCode) != SAFE7579) revert WrongSafe7579();
        _deployOnce(SAFE7579_SALT, initCode);
    }

    function _create2(bytes memory initCode) internal returns (address) {
        return _deployOnce(SALT, initCode);
    }

    function _deployOnce(bytes32 salt, bytes memory initCode) internal returns (address addr) {
        addr = _predict(salt, initCode);
        if (addr.code.length != 0) return addr;
        (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(salt, initCode));
        if (!ok || addr.code.length == 0) revert DeployFailed(addr);
    }

    function _predict(bytes32 salt, bytes memory initCode) internal pure returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), SINGLETON_FACTORY, salt, keccak256(initCode)))))
        );
    }
}
