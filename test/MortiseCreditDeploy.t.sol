// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CreditDeploy} from "../script/CreditDeploy.s.sol";
import {MortiseCreditPool} from "../src/MortiseCreditPool.sol";
import {CreditAdapter} from "../src/adapters/CreditAdapter.sol";
import {CreditPoolLocal} from "./CreditNotes.sol";

/// @notice The deployment script, against the code the live contracts have.
contract MortiseCreditDeployTest is CreditPoolLocal {
    // The code of the Safe singleton factory on Robinhood Chain.
    bytes internal constant FACTORY =
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";
    bytes32 internal constant SIGNING = keccak256("signing key");
    bytes32 internal constant PROOF = keccak256("proof key");

    CreditDeploy internal script;

    function setUp() public override {
        super.setUp();
        script = new CreditDeploy();
        vm.etch(script.SINGLETON_FACTORY(), FACTORY);
        vm.etch(server, hex"00");
        vm.etch(alice, hex"00");
    }

    function test_DeploysThePoolAndItsAdapter() public {
        (MortiseCreditPool made, CreditAdapter adapter) = script.deploy(server, SIGNING, PROOF);
        assertEq(made.TOKEN(), TOKEN);
        assertEq(address(made.VERIFIER()), SLH_DSA);
        assertEq(made.SERVER(), server);
        assertEq(made.SIGNING_KEY(), SIGNING);
        assertEq(made.PROOF_KEY(), PROOF);
        assertEq(made.CAP(), 2e6, "2 USDG a session");
        assertEq(made.LIMIT(), 25e6, "25 USDG a note");
        assertEq(made.TERM(), 30 days);
        assertEq(made.WINDOW(), 7 days);
        assertEq(address(adapter.POOL()), address(made));
        assertEq(adapter.TOKEN(), TOKEN);
    }

    function test_AnotherRunFindsWhatIsThere() public {
        (MortiseCreditPool made, CreditAdapter adapter) = script.deploy(server, SIGNING, PROOF);
        (MortiseCreditPool same, CreditAdapter too) = script.deploy(server, SIGNING, PROOF);
        assertEq(address(made), address(same));
        assertEq(address(adapter), address(too));
        (MortiseCreditPool other,) = script.deploy(alice, SIGNING, PROOF);
        assertNotEq(address(other), address(made), "another server, another pool");
    }

    function test_RevertWhen_TheServerIsNoContract() public {
        vm.expectRevert(abi.encodeWithSelector(CreditDeploy.NoCode.selector, bob));
        script.deploy(bob, SIGNING, PROOF);
    }

    function test_RevertWhen_TheVerifierIsNotThere() public {
        vm.etch(SLH_DSA, "");
        vm.expectRevert(abi.encodeWithSelector(CreditDeploy.NoCode.selector, SLH_DSA));
        script.deploy(server, SIGNING, PROOF);
    }
}
