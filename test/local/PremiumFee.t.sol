// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {BittyV1ProtocolBase} from "../../src/BittyV1ProtocolBase.sol";
import {BittyV1YieldFee} from "../../src/BittyV1YieldFee.sol";
import {BittyV1PremiumFee} from "../../src/BittyV1PremiumFee.sol";
import {UniswapUniversalTradeProtocol} from "../../src/protocols/UniswapUniversalTradeProtocol.sol";
import {AcrossBridgeProtocol, BridgeFeeTooHigh} from "../../src/protocols/AcrossBridgeProtocol.sol";
import {AaveV3Protocol} from "../../src/protocols/AaveV3Protocol.sol";
import {LidoV2Protocol} from "../../src/protocols/LidoV2Protocol.sol";
import {SkyV1Protocol} from "../../src/protocols/SkyV1Protocol.sol";
import {SkyV1EvmProtocol} from "../../src/protocols/SkyV1EvmProtocol.sol";
import {IBittyV1PremiumAware, IBittyV1PremiumYield} from "../../src/interfaces/IBittyV1Premium.sol";
import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {MockPsm3} from "./ProtocolUpgrade.t.sol";
import {CoWSwapV1Protocol} from "../../src/protocols/cowswap/CoWSwapV1Protocol.sol";
import {IBittyVaultOffchainAuth} from "../../src/interfaces/IBittyVaultOffchainAuth.sol";
import {GPv2Order} from "../../src/libs/cow/GPv2Order.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

/// A vault as the adapters see it: it owns the clone, answers the premium questions the adapters
/// still ask (CoW, the views, collecting), and authorises every order, so the CoW tests turn on the
/// appData alone.
contract PremiumVault is IBittyVaultOffchainAuth {
    uint64 public since;
    uint64 public until;

    function setPeriod(uint64 since_, uint64 until_) external {
        since = since_;
        until = until_;
    }

    function isPremium() external view returns (bool) {
        return block.timestamp < until;
    }

    function premiumPeriod() external view returns (uint64, uint64) {
        return (since, until);
    }

    /// Grants the clone the receipt allowance a real vault grants at its first withdrawal.
    function approve(address token, address spender) external {
        IERC20(token).approve(spender, type(uint256).max);
    }

    function isOffchainOrderAuthorized(address, address, address, uint256) external pure returns (bool) {
        return true;
    }

    function isOffchainCancellationAuthorized(address) external pure returns (bool) {
        return true;
    }
}

/// A vault from before premium: neither question, and a fallback that reverts, as the real one's does.
contract OldVault {
    fallback() external {
        revert();
    }
}

contract PremiumHarness {
    function isPremium(address vault) external view returns (bool) {
        return BittyV1PremiumFee.isPremium(vault);
    }

    function premiumPeriod(address vault) external view returns (uint64, uint64) {
        return BittyV1PremiumFee.premiumPeriod(vault);
    }
}

/// The yield books with a position whose worth the test sets.
contract YieldHarness is BittyV1YieldFee {
    address public vault;
    uint256 public gross;
    address public receipt;

    constructor(address vault_) {
        vault = vault_;
    }

    function setGross(uint256 g) external {
        gross = g;
    }

    function openBooks(address asset, uint64 since, uint64 until) external returns (uint256, uint256) {
        return _openBooks(asset, since, until);
    }

    function openBooksForDeposit(address asset) external returns (uint256) {
        return _openBooksForDeposit(asset);
    }

    function closeDeposit(address asset, uint256 grossBefore) external {
        _closeDeposit(asset, grossBefore);
    }

    function closeWithdrawal(address asset, uint256 grossBefore, bool deferred) external {
        _closeWithdrawal(asset, grossBefore, deferred);
    }

    function position(address asset) external view returns (Position memory) {
        return _yieldFee().positions[asset];
    }

    /// A position as an adapter from before premium left it: booked, with no gain clock.
    function setPosition(address asset, uint128 principal, uint64 gainSince) external {
        Position storage p = _yieldFee().positions[asset];
        p.booked = true;
        p.principal = principal;
        p.gainSince = gainSince;
    }

    function setReceipt(address r) external {
        receipt = r;
    }

    function _gross(address) internal view override returns (uint256) {
        return gross;
    }

    function _minFee(address) internal pure override returns (uint256) {
        return 0;
    }

    function _holder() internal view override returns (address) {
        return vault;
    }

    function _receiptToken(address) internal view override returns (address) {
        return receipt;
    }
}

contract SwapFeeHarness is UniswapUniversalTradeProtocol {
    constructor() UniswapUniversalTradeProtocol(address(1), address(2), address(3)) {}

    function feeBps(bytes memory data, bytes memory route) external pure returns (uint256) {
        return _feeBps(data, route);
    }
}

contract MockCowSettlement {
    bytes32 public immutable domainSeparator = keccak256("bitty-test-cow-domain");

    function filledAmount(bytes calldata) external pure returns (uint256) {
        return 0;
    }
}

/**
 * The vault tells the adapter it is premium on every path it drives - `premiumWithdraw`,
 * `premiumBridge`, a word on the swap data - and the adapter charges its hard-coded premium rate;
 * on the yield fee, only on the share of the gain earned while premium. A vault that says nothing, or
 * one from before premium, pays the normal fee.
 */
contract PremiumFeeTest is Test {
    address constant ASSET = address(0xA55E7);
    uint256 constant T0 = 1_000_000;

    PremiumVault vault;
    PremiumHarness harness;

    uint256 signerPk = 0xA11CE;

    function setUp() public {
        vault = new PremiumVault();
        harness = new PremiumHarness();
        vm.warp(T0);
    }

    function _clone(address impl) internal returns (address) {
        return address(new ERC1967Proxy(impl, abi.encodeCall(BittyV1ProtocolBase.initialize, (address(vault)))));
    }

    // ── asking the vault ─────────────────────────────────────────────────────────────────────────

    function test_aVaultFromBeforePremiumAnswersNo() public {
        assertFalse(harness.isPremium(address(new OldVault())));
        (uint64 since, uint64 until) = harness.premiumPeriod(address(new OldVault()));
        assertEq(since, 0);
        assertEq(until, 0);
        assertFalse(harness.isPremium(makeAddr("eoa")));
    }

    // ── the yield fee, split by time ─────────────────────────────────────────────────────────────

    /// A year of gain: 10,000 on 100,000, so the normal fee is 500 and the premium fee 250.
    function _yearOfGain(YieldHarness y) internal {
        y.setGross(100_000e6);
        y.openBooksForDeposit(ASSET);
        vm.warp(T0 + 365 days);
        y.setGross(110_000e6);
    }

    function test_withoutPremiumTheWholeGainPaysTheNormalFee() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        (, uint256 owed) = y.openBooks(ASSET, 0, 0);
        assertEq(owed, 500e6);
    }

    function test_premiumTheWholeTimePaysThePremiumFee() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        (, uint256 owed) = y.openBooks(ASSET, uint64(T0), uint64(T0 + 400 days));
        assertEq(owed, 250e6);
    }

    /// The case the split exists for: premium bought the day before a withdrawal barely moves the fee.
    function test_premiumBoughtTheDayBeforeBarelyCutsTheFee() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        uint64 dayBefore = uint64(T0 + 364 days);
        (, uint256 owed) = y.openBooks(ASSET, dayBefore, dayBefore + 365 days);
        assertApproxEqAbs(owed, 500e6 - uint256(250e6) / 365, 1, "one day in 365 at the premium rate");
    }

    function test_premiumThatEndedHalfwayCountsItsHalf() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        (, uint256 owed) = y.openBooks(ASSET, uint64(T0 - 5 days), uint64(T0 + 365 days / 2));
        assertEq(owed, 375e6);
    }

    /// A deposit pays no fee, so it never asks the vault anything.
    function test_aDepositDoesNotAskTheVault() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        vm.expectCall(address(vault), abi.encodeWithSignature("premiumPeriod()"), 0);
        vm.expectCall(address(vault), abi.encodeWithSignature("isPremium()"), 0);
        y.openBooksForDeposit(ASSET);
    }

    /// The view the app shows asks the vault, and agrees with what a premium withdrawal is charged.
    function test_theViewAsksTheVaultAndAgrees() public {
        YieldHarness y = new YieldHarness(address(vault));
        vault.setPeriod(uint64(T0 + 365 days / 2), uint64(T0 + 800 days));
        _yearOfGain(y);
        assertEq(y.feeOwed(ASSET), 375e6);
    }

    function test_premiumThatStartedHalfwayAndRunsOnCountsItsHalf() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        (, uint256 owed) = y.openBooks(ASSET, uint64(T0 + 365 days / 2), uint64(T0 + 800 days));
        assertEq(owed, 375e6);
    }

    /// Only the current run counts: one that lapsed before this gain began cuts nothing.
    function test_aRunThatEndedBeforeTheGainBeganCutsNothing() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        (, uint256 owed) = y.openBooks(ASSET, uint64(T0 - 10 days), uint64(T0 - 1 days));
        assertEq(owed, 500e6);
    }

    /// A position an adapter from before premium booked has no gain clock (0), so its gain counts as
    /// earned over all time, nearly none of it while premium: it pays about the normal fee until its
    /// books are next cleared.
    function test_aPositionFromBeforePremiumPaysAboutTheNormalFee() public {
        vm.warp(1_700_000_000);
        YieldHarness y = new YieldHarness(address(vault));
        y.setPosition(ASSET, 100_000e6, 0);
        y.setGross(110_000e6);
        (, uint256 owed) = y.openBooks(ASSET, uint64(block.timestamp - 30 days), uint64(block.timestamp + 335 days));
        assertLt(owed, 500e6, "the premium days still count");
        assertGt(owed, 499e6, "but they are 30 days of all time");
    }

    function test_noGainOwesNothingPremiumOrNot() public {
        YieldHarness y = new YieldHarness(address(vault));
        y.setGross(100_000e6);
        y.openBooksForDeposit(ASSET);
        vm.warp(T0 + 365 days);
        (, uint256 owed) = y.openBooks(ASSET, uint64(T0), uint64(T0 + 400 days));
        assertEq(owed, 0);
        (, owed) = y.openBooks(ASSET, 0, 0);
        assertEq(owed, 0);
    }

    // ── the gain clock ───────────────────────────────────────────────────────────────────────────

    function test_bookingStartsTheGainClock() public {
        YieldHarness y = new YieldHarness(address(vault));
        y.setGross(100_000e6);
        y.openBooksForDeposit(ASSET);
        BittyV1YieldFee.Position memory p = y.position(ASSET);
        assertTrue(p.booked);
        assertEq(p.principal, 100_000e6);
        assertEq(p.gainSince, T0);
    }

    /// A deposit adds principal but leaves the gain owed, so it leaves the clock too.
    function test_aDepositKeepsTheGainClock() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        uint256 before = y.openBooksForDeposit(ASSET);
        y.setGross(before + 50_000e6);
        y.closeDeposit(ASSET, before);
        BittyV1YieldFee.Position memory p = y.position(ASSET);
        assertEq(p.principal, 150_000e6);
        assertEq(p.gainSince, T0);
    }

    function test_aWithdrawalThatPaysRestartsTheGainClock() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        y.setGross(60_000e6);
        y.closeWithdrawal(ASSET, 110_000e6, false);
        BittyV1YieldFee.Position memory p = y.position(ASSET);
        assertEq(p.principal, 60_000e6);
        assertEq(p.gainSince, block.timestamp);
    }

    /// A partial withdrawal under the minimum leaves the gain owed, and with it the clock.
    function test_aWithdrawalThatDefersKeepsTheGainClock() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        y.setGross(109_000e6);
        y.closeWithdrawal(ASSET, 110_000e6, true);
        BittyV1YieldFee.Position memory p = y.position(ASSET);
        assertEq(p.principal, 99_000e6);
        assertEq(p.gainSince, T0);
    }

    /// A loss rebooks the position at what it is worth, so a new gain starts from there.
    function test_aLossRestartsTheGainClock() public {
        YieldHarness y = new YieldHarness(address(vault));
        _yearOfGain(y);
        y.setGross(90_000e6);
        (, uint256 owed) = y.openBooks(ASSET, uint64(T0), uint64(T0 + 400 days));
        assertEq(owed, 0);
        BittyV1YieldFee.Position memory p = y.position(ASSET);
        assertEq(p.principal, 90_000e6);
        assertEq(p.gainSince, block.timestamp);
    }

    // ── what holds for any period ────────────────────────────────────────────────────────────────

    function _owedFor(uint256 elapsed, uint256 gain, uint64 since, uint64 until) internal returns (uint256 owed) {
        YieldHarness y = new YieldHarness(address(vault));
        y.setGross(100_000e6);
        y.openBooksForDeposit(ASSET);
        vm.warp(T0 + elapsed);
        y.setGross(100_000e6 + gain);
        (, owed) = y.openBooks(ASSET, since, until);
        vm.warp(T0);
    }

    /// Never more than the normal fee, never less than the premium one.
    function testFuzz_theFeeLiesBetweenThePremiumAndNormalRates(
        uint256 elapsed,
        uint256 gain,
        uint256 since,
        uint256 until
    ) public {
        elapsed = bound(elapsed, 1, 10 * 365 days);
        gain = bound(gain, 1, 1e30);
        since = bound(since, 1, T0 + 12 * 365 days);
        until = bound(until, since, T0 + 13 * 365 days);
        uint256 owed = _owedFor(elapsed, gain, uint64(since), uint64(until));
        assertLe(owed, gain * 500 / 10_000);
        assertGe(owed, gain * 250 / 10_000);
    }

    /// More of the gain's time under premium never costs more.
    function testFuzz_moreTimeUnderPremiumNeverCostsMore(uint256 elapsed, uint256 since, uint256 a, uint256 b) public {
        elapsed = bound(elapsed, 1, 10 * 365 days);
        since = bound(since, 1, T0 + elapsed);
        a = bound(a, since, T0 + 11 * 365 days);
        b = bound(b, a, T0 + 11 * 365 days);
        uint256 shorter = _owedFor(elapsed, 10_000e6, uint64(since), uint64(a));
        uint256 longer = _owedFor(elapsed, 10_000e6, uint64(since), uint64(b));
        assertLe(longer, shorter);
    }

    // ── collecting, which asks the vault ─────────────────────────────────────────────────────────

    function _collectable(address holder) internal returns (YieldHarness y, MockERC20 receipt) {
        y = new YieldHarness(holder);
        receipt = new MockERC20("aUSDC", "aUSDC", 6);
        y.setReceipt(address(receipt));
        receipt.mint(holder, 110_000e6);
        _yearOfGain(y);
    }

    function test_collectingFromAPremiumVaultTakesThePremiumShare() public {
        vault.setPeriod(uint64(T0), uint64(T0 + 400 days));
        (YieldHarness y, MockERC20 receipt) = _collectable(address(vault));
        vault.approve(address(receipt), address(y));

        vm.prank(makeAddr("anyone"));
        uint256 moved = y.collectYieldFee(ASSET);

        assertEq(moved, 250e6);
        assertEq(receipt.balanceOf(y.FEE_RECIPIENT()), 250e6);
        assertEq(y.position(ASSET).gainSince, block.timestamp, "the gain clock restarts");
    }

    function test_collectingFromAVaultThatIsNotPremiumTakesTheNormalFee() public {
        (YieldHarness y, MockERC20 receipt) = _collectable(address(vault));
        vault.approve(address(receipt), address(y));
        assertEq(y.collectYieldFee(ASSET), 500e6);
    }

    /// A vault from before premium cannot answer; the view still works, at the normal fee.
    function test_aVaultFromBeforePremiumOwesTheNormalFee() public {
        YieldHarness y = new YieldHarness(address(new OldVault()));
        _yearOfGain(y);
        assertEq(y.feeOwed(ASSET), 500e6);
    }

    // ── the yield adapters ───────────────────────────────────────────────────────────────────────

    function _yieldAdapters() internal returns (address[] memory a) {
        a = new address[](4);
        a[0] = _clone(address(new AaveV3Protocol(address(1), address(2))));
        a[1] = _clone(address(new LidoV2Protocol(address(1), address(2), address(3))));
        a[2] = _clone(address(new SkyV1Protocol(address(1), address(2), address(3), address(4))));
        a[3] = _clone(
            address(new SkyV1EvmProtocol(address(1), address(2), address(new MockPsm3(address(1), address(2)))))
        );
    }

    function test_everyYieldAdapterSupportsPremium() public {
        address[] memory a = _yieldAdapters();
        for (uint256 i; i < a.length; ++i) {
            assertTrue(IBittyV1PremiumAware(a[i]).supportsPremium());
        }
    }

    /// Only the vault says what its premium period is; anyone else could hand in a long one.
    function test_onlyTheVaultCallsPremiumWithdraw() public {
        address[] memory a = _yieldAdapters();
        address stranger = makeAddr("stranger");
        for (uint256 i; i < a.length; ++i) {
            vm.prank(stranger);
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
            IBittyV1PremiumYield(a[i]).premiumWithdraw(ASSET, 1, stranger, 1, type(uint64).max);
        }
    }

    // ── the swap fee, from a word on the vault's data ────────────────────────────────────────────

    function test_theSwapFeeReadsTheVaultsWord() public {
        SwapFeeHarness h = new SwapFeeHarness();
        bytes memory route = new bytes(70); // not a whole number of words, as a real route rarely is
        bytes memory plain = abi.encode(address(1), uint256(2), address(3), uint256(4), route);

        assertEq(h.feeBps(plain, route), 20, "nothing appended: the normal fee");
        assertEq(h.feeBps(bytes.concat(plain, bytes32(uint256(1))), route), 10, "premium");
        assertEq(h.feeBps(bytes.concat(plain, bytes32(uint256(2))), route), 20, "only 1 means premium");
        assertEq(
            h.feeBps(bytes.concat(plain, bytes32(uint256(1)), bytes32(uint256(1))), route),
            20,
            "only exactly one word more"
        );
    }

    function test_theSwapWordForAnyRouteLength() public {
        SwapFeeHarness h = new SwapFeeHarness();
        uint256[4] memory lengths = [uint256(0), 1, 32, 64];
        for (uint256 i; i < lengths.length; ++i) {
            bytes memory route = new bytes(lengths[i]);
            bytes memory plain = abi.encode(address(1), uint256(2), address(3), uint256(4), route);
            assertEq(h.feeBps(plain, route), 20);
            assertEq(h.feeBps(bytes.concat(plain, bytes32(uint256(1))), route), 10);
        }
    }

    /// The word is read from the end of the data, so it is never a byte of the route: a route whose
    /// last word is 1 does not make a vault premium.
    function test_aRouteEndingInOneIsNotTheWord() public {
        SwapFeeHarness h = new SwapFeeHarness();
        bytes memory route = abi.encode(uint256(1));
        assertEq(h.feeBps(abi.encode(address(1), uint256(2), address(3), uint256(4), route), route), 20);
    }

    // ── the bridge fee ceiling ───────────────────────────────────────────────────────────────────

    function test_premiumBridgeHoldsThePremiumCeiling() public {
        AcrossBridgeProtocol a = AcrossBridgeProtocol(
            payable(_clone(address(new AcrossBridgeProtocol(address(1), address(2), address(0), 0))))
        );
        assertTrue(a.supportsPremium());

        // 15 bps: over the premium ceiling (10), under the normal one (20).
        vm.prank(address(vault));
        vm.expectRevert(BridgeFeeTooHigh.selector);
        a.premiumBridge(address(0x7), 10_000, 15, "");

        vm.prank(address(vault));
        try a.bridge(address(0x7), 10_000, 15, "") {}
        catch (bytes memory reason) {
            assertTrue(bytes4(reason) != BridgeFeeTooHigh.selector, "the normal ceiling allows 15 bps");
        }
    }

    // ── CoW: the fee is in the signed appData ────────────────────────────────────────────────────

    function _cow() internal returns (CoWSwapV1Protocol c, MockCowSettlement s) {
        s = new MockCowSettlement();
        c = CoWSwapV1Protocol(payable(_clone(address(new CoWSwapV1Protocol(address(s), address(3))))));
    }

    function _premium() internal {
        vault.setPeriod(uint64(block.timestamp), uint64(block.timestamp + 365 days));
    }

    function _accepts(CoWSwapV1Protocol c, MockCowSettlement s, bytes32 appData) internal view returns (bool) {
        GPv2Order.Data memory order = GPv2Order.Data({
            sellToken: IERC20(address(0x1111)),
            buyToken: IERC20(address(0x2222)),
            receiver: address(vault),
            sellAmount: 1e18,
            buyAmount: 2000e6,
            validTo: uint32(block.timestamp + 3600),
            appData: appData,
            feeAmount: 0,
            kind: GPv2Order.KIND_SELL,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
        (uint8 v, bytes32 r, bytes32 sg) = vm.sign(signerPk, c.vaultOrderDigest(order));
        bytes memory sig = abi.encode(order, abi.encodePacked(r, sg, v), uint256(0));
        return c.isValidSignature(GPv2Order.hash(order, s.domainSeparator()), sig) == bytes4(0x1626ba7e);
    }

    /// The JSON is now assembled from pieces; a vault that is not premium must still get the exact
    /// bytes the off-chain layer already posts, or every existing order would stop validating.
    function test_aVaultThatIsNotPremiumKeepsTheExactAppData() public {
        (CoWSwapV1Protocol c,) = _cow();
        assertEq(c.appData(), c.APP_DATA());
        assertEq(keccak256(bytes(c.fullAppData())), c.APP_DATA());
        assertEq(
            c.twapFullAppData(42),
            '{"appCode":"BittyVault","environment":"42","metadata":{"partnerFee":{"bps":20,"recipient":"0xF0E7f6998B362BD15CF819C7EBfcaCe8865FECA0"}},"version":"1.3.0"}'
        );
    }

    /// The pinned premium hash must be the hash of the JSON the off-chain layer is handed.
    function test_thePremiumAppDataHashesThePremiumJson() public {
        (CoWSwapV1Protocol c,) = _cow();
        _premium();
        assertEq(c.partnerFeeBps(), 10);
        assertEq(
            c.fullAppData(),
            '{"appCode":"BittyVault","metadata":{"partnerFee":{"bps":10,"recipient":"0xF0E7f6998B362BD15CF819C7EBfcaCe8865FECA0"}},"version":"1.3.0"}'
        );
        assertEq(keccak256(bytes(c.fullAppData())), c.PREMIUM_APP_DATA());
        assertEq(c.appData(), c.PREMIUM_APP_DATA());
    }

    function test_aPremiumVaultsOrdersCarryThePremiumFee() public {
        (CoWSwapV1Protocol c, MockCowSettlement s) = _cow();
        _premium();
        assertTrue(_accepts(c, s, c.PREMIUM_APP_DATA()), "the premium appData");
        assertFalse(_accepts(c, s, c.APP_DATA()), "not the normal one: the app must post what the vault pays");
    }

    function test_aVaultThatIsNotPremiumCannotUseThePremiumAppData() public {
        (CoWSwapV1Protocol c, MockCowSettlement s) = _cow();
        assertFalse(_accepts(c, s, c.PREMIUM_APP_DATA()));
        assertTrue(_accepts(c, s, c.APP_DATA()));
    }
}
