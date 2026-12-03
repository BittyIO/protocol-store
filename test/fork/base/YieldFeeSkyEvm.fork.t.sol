// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {TestProxy} from "../../helpers/Proxy.sol";
import {Test} from "forge-std/Test.sol";
import {SkyV1EvmProtocol} from "protocol-contracts/src/protocols/SkyV1EvmProtocol.sol";
import {base} from "../../../script/addresses.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// The yield fee on Sky's PSM3 adapter (Base; Arbitrum runs the same code). The test plays the vault.
contract YieldFeeSkyEvmFork is Test {
    address constant COLLECTOR = 0xF0E7f6998B362BD15CF819C7EBfcaCe8865FECA0;
    address payee = makeAddr("payee");
    SkyV1EvmProtocol sky;
    IERC20 usdc = IERC20(base.USDC);
    uint256 t0;
    uint64 since;
    uint64 until;

    /// Asked by the views and collecting; a premium withdrawal is handed the period instead.
    function premiumPeriod() external view returns (uint64, uint64) {
        return (since, until);
    }

    function setUp() public {
        vm.createSelectFork("base");
        t0 = block.timestamp;
        sky = SkyV1EvmProtocol(
            TestProxy.deploy(address(new SkyV1EvmProtocol(base.USDC, base.S_USDS, base.SKY_PSM3)), address(this))
        );
        deal(address(usdc), address(this), 1_000_000e6);
        usdc.approve(address(sky), type(uint256).max);
        sky.deposit(address(usdc), 100_000e6);
        IERC20(base.S_USDS).approve(address(sky), type(uint256).max);
        vm.warp(t0 + 365 days);
    }

    function test_feeIsFivePercentOfTheGain() public view {
        uint256 gain = (sky.getBalance(address(usdc)) + sky.feeOwed(address(usdc))) - sky.principalOf(address(usdc));
        assertGt(gain, 0, "sUSDS earned over the year");
        assertApproxEqAbs(sky.feeOwed(address(usdc)), gain * 500 / 10_000, 1);
    }

    function test_anyoneCollectsTheFeeOwedInSUsds() public {
        IERC20 sUsds = IERC20(base.S_USDS);
        uint256 owed = sky.feeOwed(address(usdc));
        uint256 net = sky.getBalance(address(usdc));
        uint256 c0 = sUsds.balanceOf(COLLECTOR);

        vm.prank(makeAddr("anyone"));
        uint256 moved = sky.collectYieldFee(address(usdc));

        assertEq(sUsds.balanceOf(COLLECTOR) - c0, moved, "sUSDS to the collector");
        assertEq(sky.feeOwed(address(usdc)), 0, "gain settled");
        assertApproxEqAbs(sky.getBalance(address(usdc)), net, 2, "the vault's net balance is unchanged");
    }

    function test_withdrawPaysRecipientExactlyAndTheCollectorTheFee() public {
        uint256 owed = sky.feeOwed(address(usdc));
        uint256 c0 = usdc.balanceOf(COLLECTOR);
        assertEq(sky.withdraw(address(usdc), 10_000e6, payee), 10_000e6);
        assertEq(usdc.balanceOf(payee), 10_000e6);
        assertEq(usdc.balanceOf(COLLECTOR) - c0, owed);
        assertEq(sky.feeOwed(address(usdc)), 0);
        assertEq(usdc.balanceOf(address(sky)), 0, "nothing left in the clone");
    }

    function test_withdrawMax() public {
        uint256 owed = sky.feeOwed(address(usdc));
        uint256 net = sky.getBalance(address(usdc));
        uint256 c0 = usdc.balanceOf(COLLECTOR);
        uint256 delivered = sky.withdraw(address(usdc), type(uint256).max, payee);
        assertEq(usdc.balanceOf(COLLECTOR) - c0, owed);
        assertEq(usdc.balanceOf(payee), delivered);
        assertApproxEqAbs(delivered, net, 1);
        assertEq(IERC20(base.S_USDS).balanceOf(address(this)), 0);
    }

    function test_depositPaysNothingAndTheGainStaysOwed() public {
        uint256 owed = sky.feeOwed(address(usdc));
        uint256 c0 = usdc.balanceOf(COLLECTOR);
        sky.deposit(address(usdc), 50_000e6);
        assertEq(usdc.balanceOf(COLLECTOR), c0, "nothing paid on a deposit");
        assertApproxEqAbs(sky.feeOwed(address(usdc)), owed, 1, "the gain is still owed");
    }

    function test_premiumTheWholeYearPaysHalfTheFee() public {
        uint256 normal = sky.feeOwed(address(usdc));
        assertGt(normal, 0);
        since = uint64(t0);
        until = uint64(t0 + 400 days);
        assertApproxEqAbs(sky.feeOwed(address(usdc)), normal / 2, 1, "the view asks the vault");

        uint256 net = sky.getBalance(address(usdc));
        uint256 c0 = usdc.balanceOf(COLLECTOR);
        uint256 delivered = sky.premiumWithdraw(address(usdc), type(uint256).max, payee, since, until);
        assertApproxEqAbs(delivered, net, 1);
        assertApproxEqAbs(usdc.balanceOf(COLLECTOR) - c0, normal / 2, 1);
    }

    /**
     * Halving the fee brings more of them under the partial-withdrawal minimum (100 USDC), which a
     * partial withdrawal of principal then leaves owed rather than pays - as it does for any fee
     * under it. The gain and its clock stay, so the premium share is kept for when it is paid.
     */
    function test_aPremiumFeeUnderTheMinimumStaysOwed() public {
        since = uint64(t0);
        until = uint64(t0 + 400 days);
        uint256 owed = sky.feeOwed(address(usdc));
        assertLt(owed, 100e6, "a year on 100,000 at half the rate");

        uint256 c0 = usdc.balanceOf(COLLECTOR);
        assertEq(sky.premiumWithdraw(address(usdc), 10_000e6, payee, since, until), 10_000e6);
        assertEq(usdc.balanceOf(COLLECTOR), c0, "left owed");
        assertApproxEqAbs(sky.feeOwed(address(usdc)), owed, 1, "at the premium share");
    }

    function test_premiumBoughtHalfwayPaysThreeQuarters() public {
        uint256 normal = sky.feeOwed(address(usdc));
        since = uint64(t0 + 365 days / 2);
        until = uint64(t0 + 800 days);
        uint256 c0 = usdc.balanceOf(COLLECTOR);
        sky.premiumWithdraw(address(usdc), type(uint256).max, payee, since, until);
        assertApproxEqAbs(usdc.balanceOf(COLLECTOR) - c0, normal * 3 / 4, 2);
        assertEq(IERC20(base.S_USDS).balanceOf(address(this)), 0);
    }
}
