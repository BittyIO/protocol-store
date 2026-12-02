// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {TestProxy} from "../../helpers/Proxy.sol";
import {AaveV3Protocol} from "protocol-contracts/src/protocols/AaveV3Protocol.sol";
import {SkyV1Protocol} from "protocol-contracts/src/protocols/SkyV1Protocol.sol";
import {LidoV2Protocol} from "protocol-contracts/src/protocols/LidoV2Protocol.sol";
import {mainnet} from "../../../script/addresses.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {WETH} from "solmate/tokens/WETH.sol";
import {YieldFeeHelpers, MockUnstETH} from "./YieldFee.fork.t.sol";

/**
 * The test plays a premium vault: it owns the clone, hands its premium period to `premiumWithdraw`
 * as the vault does, and answers {premiumPeriod} for the views and collecting, which ask it.
 */
abstract contract PremiumVaultFork is YieldFeeHelpers {
    uint64 since;
    uint64 until;
    uint256 t0;

    function premiumPeriod() external view returns (uint64, uint64) {
        return (since, until);
    }

    function _premium(uint256 from, uint256 to) internal {
        since = uint64(from);
        until = uint64(to);
    }

    function _premiumFee(uint256 gain) internal pure returns (uint256) {
        return gain * 250 / 10_000;
    }
}

contract YieldFeePremiumAaveFork is PremiumVaultFork {
    AaveV3Protocol aave;
    IERC20 usdc = IERC20(mainnet.USDC);
    IERC20 aUsdc;

    function setUp() public {
        vm.createSelectFork("mainnet");
        t0 = block.timestamp;
        aave = AaveV3Protocol(
            TestProxy.deploy(address(new AaveV3Protocol(mainnet.AAVE_V3, mainnet.POOL_DATA_PROVIDER)), address(this))
        );
        // Large enough that half a year's fee still clears the partial-withdrawal minimum (100 USDC).
        deal(address(usdc), address(this), 10_000_000e6);
        usdc.approve(address(aave), type(uint256).max);
        aave.deposit(address(usdc), 1_000_000e6);
        aUsdc = IERC20(aave.receiptTokenOf(address(usdc)));
        aUsdc.approve(address(aave), type(uint256).max);
    }

    function _earnAYear() internal returns (uint256 gain) {
        uint256 before = aUsdc.balanceOf(address(this));
        vm.warp(t0 + 365 days);
        gain = aUsdc.balanceOf(address(this)) - before;
        assertGt(gain, 10_000e6);
    }

    function test_premiumTheWholeYearPaysHalfTheFee() public {
        _premium(t0, t0 + 400 days);
        uint256 gain = _earnAYear();
        uint256 c0 = usdc.balanceOf(COLLECTOR);

        uint256 delivered = aave.premiumWithdraw(address(usdc), 10_000e6, payee, since, until);

        assertEq(delivered, 10_000e6);
        assertEq(usdc.balanceOf(payee), 10_000e6, "the recipient gets exactly the amount");
        assertApproxEqAbs(usdc.balanceOf(COLLECTOR) - c0, _premiumFee(gain), 2, "2.5% of the gain");
        assertEq(aave.feeOwed(address(usdc)), 0, "gain settled");
    }

    function test_premiumBoughtTheDayBeforePaysAboutTheNormalFee() public {
        uint256 gain = _earnAYear();
        _premium(block.timestamp - 1 days, block.timestamp + 364 days);
        uint256 c0 = usdc.balanceOf(COLLECTOR);

        aave.premiumWithdraw(address(usdc), 10_000e6, payee, since, until);

        uint256 fee = usdc.balanceOf(COLLECTOR) - c0;
        assertLt(fee, _fee(gain));
        assertApproxEqRel(fee, _fee(gain), 0.002e18, "a day in 365 at the premium rate");
    }

    /// The fee the app shows, which asks the vault, is what a premium withdrawal is charged.
    function test_theViewAgreesWithWhatIsCharged() public {
        _premium(t0 + 365 days / 2, t0 + 800 days);
        _earnAYear();
        uint256 owed = aave.feeOwed(address(usdc));
        uint256 net = aave.getBalance(address(usdc));
        uint256 c0 = usdc.balanceOf(COLLECTOR);

        uint256 delivered = aave.premiumWithdraw(address(usdc), type(uint256).max, payee, since, until);

        assertEq(usdc.balanceOf(COLLECTOR) - c0, owed);
        assertApproxEqAbs(delivered, net, 2);
        assertEq(aUsdc.balanceOf(address(this)), 0);
    }

    /// The vault decides: a plain withdrawal pays the normal fee whatever the vault's period.
    function test_aPlainWithdrawalPaysTheNormalFee() public {
        _premium(t0, t0 + 400 days);
        uint256 gain = _earnAYear();
        uint256 c0 = usdc.balanceOf(COLLECTOR);
        aave.withdraw(address(usdc), 10_000e6, payee);
        assertApproxEqAbs(usdc.balanceOf(COLLECTOR) - c0, _fee(gain), 2);
    }

    function test_collectingFromAPremiumVaultTakesThePremiumShare() public {
        _premium(t0, t0 + 400 days);
        uint256 gain = _earnAYear();
        uint256 c0 = aUsdc.balanceOf(COLLECTOR);
        vm.prank(makeAddr("anyone"));
        aave.collectYieldFee(address(usdc));
        assertApproxEqAbs(aUsdc.balanceOf(COLLECTOR) - c0, _premiumFee(gain), 3);
    }

    /// After a withdrawal that paid, the gain clock restarts: the next year is all premium.
    function test_theNextGainIsTimedFromTheLastSettlement() public {
        _earnAYear();
        aave.withdraw(address(usdc), 1_000e6, payee); // settles at the normal rate, before premium
        _premium(block.timestamp, block.timestamp + 730 days);
        uint256 before = aUsdc.balanceOf(address(this));
        vm.warp(block.timestamp + 365 days);
        uint256 gain = aUsdc.balanceOf(address(this)) - before;
        assertApproxEqAbs(aave.feeOwed(address(usdc)), _premiumFee(gain), 2);
    }

    function test_onlyTheVaultCallsPremiumWithdraw() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        aave.premiumWithdraw(address(usdc), 1e6, stranger, 1, type(uint64).max);
    }
}

contract YieldFeePremiumSkyFork is PremiumVaultFork {
    SkyV1Protocol sky;
    IERC20 usdc = IERC20(mainnet.USDC);

    function setUp() public {
        vm.createSelectFork("mainnet");
        t0 = block.timestamp;
        sky = SkyV1Protocol(
            TestProxy.deploy(
                address(new SkyV1Protocol(mainnet.USDC, mainnet.USDS, mainnet.S_USDS, mainnet.SKY_PSM)), address(this)
            )
        );
        deal(address(usdc), address(this), 1_000_000e6);
        usdc.approve(address(sky), type(uint256).max);
        sky.deposit(address(usdc), 100_000e6);
        IERC20(mainnet.S_USDS).approve(address(sky), type(uint256).max);
        vm.warp(t0 + 365 days);
    }

    function test_premiumTheWholeYearPaysHalfTheFee() public {
        uint256 normal = sky.feeOwed(address(usdc));
        assertGt(normal, 0);
        _premium(t0, t0 + 400 days);
        uint256 c0 = usdc.balanceOf(COLLECTOR);
        sky.premiumWithdraw(address(usdc), type(uint256).max, payee, since, until);
        assertApproxEqAbs(usdc.balanceOf(COLLECTOR) - c0, normal / 2, 1);
    }
}

contract YieldFeePremiumLidoFork is PremiumVaultFork {
    LidoV2Protocol lido;
    MockUnstETH queue;
    WETH weth = WETH(payable(mainnet.WETH));
    IERC20 stETH = IERC20(mainnet.STETH);

    function setUp() public {
        vm.createSelectFork("mainnet");
        t0 = block.timestamp;
        queue = new MockUnstETH(mainnet.STETH);
        lido = LidoV2Protocol(
            payable(TestProxy.deploy(
                    address(new LidoV2Protocol(mainnet.STETH, address(queue), mainnet.WETH)), address(this)
                ))
        );
        deal(address(weth), address(this), 100 ether);
        weth.approve(address(lido), type(uint256).max);
        stETH.approve(address(lido), type(uint256).max);
        lido.deposit(address(weth), 10 ether);
        vm.warp(t0 + 365 days);
        // stETH rebases only on Lido's oracle report; a gift of stETH stands in for a year's rewards.
        address h = makeAddr("stEthHolder");
        vm.deal(h, 5 ether);
        vm.prank(h);
        (bool ok,) = mainnet.STETH.call{value: 4.5 ether}("");
        require(ok, "stake for stETH");
        vm.prank(h);
        stETH.transfer(address(this), 4 ether);
    }

    /// Lido's fee rides in the withdrawal request and is paid at the claim; the premium share with it.
    function test_premiumTheWholeYearRequestsHalfTheFee() public {
        _premium(t0, t0 + 400 days);
        uint256 owed = lido.feeOwed(address(weth));
        assertApproxEqAbs(owed, _premiumFee(4 ether), 4);

        lido.premiumWithdraw(address(weth), 5 ether, address(this), since, until);
        uint256 requested = stETH.balanceOf(address(queue));
        assertApproxEqAbs(requested, 5 ether + owed, 4, "the request carries the amount and the premium fee");

        vm.deal(address(queue), requested);
        queue.setPayout(requested);
        uint256 c0 = weth.balanceOf(COLLECTOR);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        lido.claimWithdrawals(ids);
        assertApproxEqAbs(weth.balanceOf(COLLECTOR) - c0, owed, 4);
    }
}
