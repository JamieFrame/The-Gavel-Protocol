// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../utils/TestSetup.sol";
import "../utils/NFTTestSetup.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

// ============================================================================
// SR4 — independent reproduction of known issues KI-5, KI-6 and DC-1
// ============================================================================
//
// KI-5  finalizeAuction mints both position NFTs with _safeMint (PositionNFT / NFTPositionNFT,
//       OpenZeppelin ERC721Upgradeable v5.0.0). A winning bidder (or a borrower) that is a contract
//       whose onERC721Received reverts, or that has no hook, makes every finalizeAuction call revert
//       until the 3-day finalisation window has passed. A floor bid (repayment == principal)
//       collapses auctionEnd to the current block, so nobody can outbid the contract.
// KI-6  NFTLoanProtocol returns NFT collateral with safeTransferFrom to msg.sender / the borrower.
//       A borrower contract without a receiver hook cannot get its collateral back on any path
//       (V-01); a lender-position holder without a hook cannot claim it (F-S8) until it moves the
//       position to an address that can receive; the same holds for a borrower-position holder that
//       repays.
// DC-1  FINALIZATION_WINDOW is 3 days, MIN/MAX_AUCTION_DURATION 1/7 days, on both stacks.
//
// Revert data. Our own helper contracts below are written for this file. Receiver checks surface as:
//   - SR4Rejected()                  from RejectingReceiver.onERC721Received (bubbled by _safeMint)
//   - ERC721InvalidReceiver(address) from OpenZeppelin v5.0.0 when the receiver has no hook
// KI-6 cases use SR4Collection, an OpenZeppelin ERC721 (lib/openzeppelin-contracts v5.0.0), as the
// collateral collection, so the collateral transfers raise the standard ERC721InvalidReceiver.
// (TestMockERC721 in NFTTestSetup reverts with the string "Non-receiver" instead.)
//
// Cases (runbook SR4, Phase 1):
//   KI-5 LoanProtocol      1 floor-bid veto · 2 no-hook winner · 3 window boundary and claims
//                          4 natural-end winner (4b: displaced before the end) · 5 option variant
//                          6 non-receiver borrower · 7 pause extends the window · 8 EOA control
//   KI-5 NFTLoanProtocol   9 case 1 on the NFT stack, EOA borrower
//   KI-6 NFTLoanProtocol   10a-c V-01 non-receiver borrower · 11 F-S8 mechanism
//                          12 F-S8 premise (transfer out after markDefault) · 13 claim-only holder
//                          14 repay variant (14b: holder does not act) · 15 controls
//   DC-1                   16 constants on both stacks
//   Fork                   17 case 1 against the live LoanProtocol proxy (SR4Fork_ReceiverHooks).
//                          Skipped unless ARB_RPC_URL is set; block defaults to SR4_FORK_BLOCK and can
//                          be overridden with SR4_FORK_BLOCK. Nothing is sent to the network.
// ============================================================================

// ----------------------------------------------------------------------------
// Helper contracts
// ----------------------------------------------------------------------------

/// @dev A contract account operated by `operator`: it can call anything (bid, claim, approve,
///      transfer a held ERC-721, settle) and bubbles the callee's revert data unchanged.
abstract contract SR4ContractAccount {
    address public immutable operator;

    constructor(address _operator) {
        operator = _operator;
    }

    function exec(address target, bytes calldata data) external returns (bytes memory ret) {
        require(msg.sender == operator, "SR4: not operator");
        bool ok;
        (ok, ret) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

/// @dev Has no onERC721Received at all
contract NoReceiver is SR4ContractAccount {
    constructor(address _operator) SR4ContractAccount(_operator) {}
}

/// @dev onERC721Received reverts SR4Rejected() unless the operator switches acceptance on
contract RejectingReceiver is SR4ContractAccount {
    error SR4Rejected();

    bool public accepting;

    constructor(address _operator) SR4ContractAccount(_operator) {}

    function setAccepting(bool on) external {
        require(msg.sender == operator, "SR4: not operator");
        accepting = on;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external view returns (bytes4) {
        if (!accepting) revert SR4Rejected();
        return this.onERC721Received.selector;
    }
}

/// @dev Case 13: a holder whose only capability is claimCollateral (no transfer, no approve, no hook)
contract ClaimOnlyHolder {
    NFTLoanProtocol public immutable nlp;

    constructor(NFTLoanProtocol _nlp) {
        nlp = _nlp;
    }

    function claimCollateral(uint256 loanId) external {
        nlp.claimCollateral(loanId);
    }
}

/// @dev OpenZeppelin v5.0.0 ERC721 collection for KI-6 collateral
contract SR4Collection is ERC721 {
    constructor() ERC721("SR4 Collection", "SR4") {}

    function mint(address to, uint256 tokenId) external {
        _mint(to, tokenId);
    }
}

abstract contract SR4Shared is Test {
    function _invalidReceiver(address who) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IERC721Errors.ERC721InvalidReceiver.selector, who);
    }

    function _rejected() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(RejectingReceiver.SR4Rejected.selector);
    }
}

// ============================================================================
// KI-5 on LoanProtocol (cases 1-8) and DC-1 (case 16, LoanProtocol)
// ============================================================================

contract SR4_ReceiverHooks_LoanProtocol is TestSetup, SR4Shared {
    address internal thirdParty = makeAddr("sr4-third-party");

    // ------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------

    /// @dev A RejectingReceiver funded with one loan amount and approved for the protocol
    function _rejecting() internal returns (RejectingReceiver r) {
        r = new RejectingReceiver(address(this));
        loanToken.mint(address(r), DEFAULT_LOAN_AMOUNT);
        r.exec(address(loanToken), abi.encodeCall(TestMockERC20.approve, (address(protocol), type(uint256).max)));
    }

    function _bidAs(SR4ContractAccount who, uint256 auctionId, uint256 repayment) internal {
        who.exec(address(protocol), abi.encodeCall(LoanProtocol.placeBid, (auctionId, repayment)));
    }

    function _end(uint256 auctionId) internal view returns (uint256) {
        return protocol.getAuction(auctionId).auctionEnd;
    }

    function _assertNoLoan(uint256 id) internal view {
        assertEq(protocol.getLoan(id).borrower, address(0), "loan exists");
        assertFalse(positionNFT.exists(positionNFT.getBorrowerTokenId(id)), "borrower position minted");
        assertFalse(positionNFT.exists(positionNFT.getLenderTokenId(id)), "lender position minted");
        assertEq(uint8(protocol.getAuction(id).status), uint8(LoanProtocol.AuctionStatus.OPEN), "not OPEN");
    }

    /// @dev Honest first bid, then the RejectingReceiver bids the floor (case 1 set-up)
    function _floorVeto() internal returns (uint256 id, RejectingReceiver r) {
        r = _rejecting();
        id = _depositAndCreateAuction();
        vm.prank(lender);
        protocol.placeBid(id, DEFAULT_MAX_REPAYMENT);
        _bidAs(r, id, DEFAULT_LOAN_AMOUNT);
    }

    function _finalizeRevertsFromEveryone(uint256 id, bytes memory err) internal {
        vm.prank(borrower);
        vm.expectRevert(err);
        protocol.finalizeAuction(id);
        vm.prank(lender);
        vm.expectRevert(err);
        protocol.finalizeAuction(id);
        vm.prank(thirdParty);
        vm.expectRevert(err);
        protocol.finalizeAuction(id);
    }

    // ------------------------------------------------------------------------
    // Case 1 — floor-bid veto
    // ------------------------------------------------------------------------

    function test_case1_floorBidVeto() public {
        (uint256 id, RejectingReceiver r) = _floorVeto();
        LoanProtocol.Auction memory a = protocol.getAuction(id);
        assertEq(a.currentBidder, address(r), "winner");
        assertEq(a.currentBid, DEFAULT_LOAN_AMOUNT, "floor");
        assertEq(a.auctionEnd, block.timestamp, "auctionEnd not collapsed");
        assertEq(loanToken.balanceOf(address(r)), 0, "escrow not taken");
        assertEq(protocol.getPendingRefund(lender, address(loanToken)), DEFAULT_LOAN_AMOUNT, "honest refund");

        // Nobody can bid any more
        vm.prank(lender2);
        vm.expectRevert(LoanProtocol.AuctionEnded.selector);
        protocol.placeBid(id, DEFAULT_LOAN_AMOUNT);

        // The borrower cannot cancel
        vm.prank(borrower);
        vm.expectRevert(LoanProtocol.HasBids.selector);
        protocol.cancelAuction(id);

        // Borrower, honest lender and a third party all fail to finalise
        _finalizeRevertsFromEveryone(id, _rejected());
        _assertNoLoan(id);

        emit log("KI-5 case 1 (LoanProtocol floor-bid veto)");
        emit log_named_uint("  floor bid / auctionEnd timestamp", a.auctionEnd);
        emit log_named_decimal_uint("  attacker escrow (USDC)", DEFAULT_LOAN_AMOUNT, 6);
    }

    // ------------------------------------------------------------------------
    // Case 2 — no-hook winner
    // ------------------------------------------------------------------------

    function test_case2_noHookWinner() public {
        NoReceiver n = new NoReceiver(address(this));
        loanToken.mint(address(n), DEFAULT_LOAN_AMOUNT);
        n.exec(address(loanToken), abi.encodeCall(TestMockERC20.approve, (address(protocol), type(uint256).max)));
        uint256 id = _depositAndCreateAuction();
        _bidAs(n, id, DEFAULT_LOAN_AMOUNT);

        _finalizeRevertsFromEveryone(id, _invalidReceiver(address(n)));
        _assertNoLoan(id);
    }

    // ------------------------------------------------------------------------
    // Case 3 — window boundary and the claims after it
    // ------------------------------------------------------------------------

    function test_case3_windowBoundaryAndClaims() public {
        uint256 borrowerWbtcStart = collateralToken.balanceOf(borrower);
        (uint256 id, RejectingReceiver r) = _floorVeto();
        uint256 end = _end(id);
        uint256 lastFinalize = end + FINALIZATION_WINDOW;

        // Last second of the window: finalisation still attempted (and vetoed); expiry not yet open
        vm.warp(lastFinalize);
        vm.expectRevert(_rejected());
        protocol.finalizeAuction(id);
        vm.expectRevert(LoanProtocol.FinalizationWindowActive.selector);
        r.exec(address(protocol), abi.encodeCall(LoanProtocol.claimExpiredAuction, (id)));
        vm.prank(borrower);
        vm.expectRevert(LoanProtocol.FinalizationWindowActive.selector);
        protocol.claimExpiredAuction(id);

        // One second later
        vm.warp(lastFinalize + 1);
        vm.expectRevert(LoanProtocol.FinalizationWindowExpired.selector);
        protocol.finalizeAuction(id);

        // Attacker escrow returned in full
        r.exec(address(protocol), abi.encodeCall(LoanProtocol.claimExpiredAuction, (id)));
        assertEq(loanToken.balanceOf(address(r)), DEFAULT_LOAN_AMOUNT, "attacker escrow");

        // Honest bidder refunded through claimRefund
        uint256 lenderBefore = loanToken.balanceOf(lender);
        vm.prank(lender);
        protocol.claimRefund(address(loanToken));
        assertEq(loanToken.balanceOf(lender) - lenderBefore, DEFAULT_LOAN_AMOUNT, "honest refund");

        // Borrower's collateral back in collateralBalances, then withdrawn
        vm.prank(borrower);
        protocol.claimExpiredAuction(id);
        assertEq(protocol.getCollateralBalance(borrower, address(collateralToken)), DEFAULT_COLLATERAL);
        vm.prank(borrower);
        protocol.withdrawCollateral(address(collateralToken), DEFAULT_COLLATERAL);
        assertEq(collateralToken.balanceOf(borrower), borrowerWbtcStart, "collateral not withdrawn");
        assertEq(uint8(protocol.getAuction(id).status), uint8(LoanProtocol.AuctionStatus.EXPIRED));
        assertEq(loanToken.balanceOf(address(protocol)), 0, "funds left in protocol");

        emit log("KI-5 case 3 (window boundary)");
        emit log_named_uint("  auctionEnd", end);
        emit log_named_uint("  last finalisation second (vetoed)", lastFinalize);
        emit log_named_uint("  first expiry-claim second", lastFinalize + 1);
        emit log_named_decimal_uint("  attacker escrow returned (USDC)", DEFAULT_LOAN_AMOUNT, 6);
        emit log_named_decimal_uint("  honest bidder refund (USDC)", DEFAULT_LOAN_AMOUNT, 6);
        emit log_named_decimal_uint("  borrower collateral withdrawn (WBTC)", DEFAULT_COLLATERAL, 8);
    }

    // ------------------------------------------------------------------------
    // Case 4 — natural-end winner at a normal rate (no floor bid)
    // ------------------------------------------------------------------------

    uint256 internal constant NORMAL_BID = DEFAULT_MAX_REPAYMENT - DEFAULT_BID_STEP; // 54,900 USDC

    function test_case4_naturalEndWinner() public {
        RejectingReceiver r = _rejecting();
        uint256 id = _depositAndCreateAuction();
        uint256 scheduledEnd = _end(id);
        vm.prank(lender);
        protocol.placeBid(id, DEFAULT_MAX_REPAYMENT);
        _bidAs(r, id, NORMAL_BID);
        assertEq(_end(id), scheduledEnd, "auctionEnd moved without a floor bid");

        // Still open: finalisation not yet possible, bids still accepted (not exercised here)
        vm.expectRevert(LoanProtocol.AuctionStillOpen.selector);
        protocol.finalizeAuction(id);

        // Nobody outbids; at the natural end the contract winner vetoes finalisation
        vm.warp(scheduledEnd);
        vm.prank(lender2);
        vm.expectRevert(LoanProtocol.AuctionEnded.selector);
        protocol.placeBid(id, NORMAL_BID - DEFAULT_BID_STEP);
        _finalizeRevertsFromEveryone(id, _rejected());
        vm.warp(scheduledEnd + FINALIZATION_WINDOW);
        vm.expectRevert(_rejected());
        protocol.finalizeAuction(id);
        _assertNoLoan(id);

        vm.warp(scheduledEnd + FINALIZATION_WINDOW + 1);
        r.exec(address(protocol), abi.encodeCall(LoanProtocol.claimExpiredAuction, (id)));
        assertEq(loanToken.balanceOf(address(r)), DEFAULT_LOAN_AMOUNT, "attacker escrow");
    }

    /// @dev Case 4b: before the natural end, an earlier (or any) bidder displaces the contract with a
    ///      better bid, and the auction then finalises normally. Without a floor bid the veto needs
    ///      the contract to remain the best bid at the end.
    function test_case4b_naturalEnd_displacedBeforeEnd() public {
        RejectingReceiver r = _rejecting();
        uint256 id = _depositAndCreateAuction();
        uint256 scheduledEnd = _end(id);
        vm.prank(lender);
        protocol.placeBid(id, DEFAULT_MAX_REPAYMENT);
        _bidAs(r, id, NORMAL_BID);

        // The earlier bidder comes back one step lower, one second before the end
        vm.warp(scheduledEnd - 1);
        vm.prank(lender);
        protocol.placeBid(id, NORMAL_BID - DEFAULT_BID_STEP);
        assertEq(protocol.getAuction(id).currentBidder, lender);
        assertEq(protocol.getPendingRefund(address(r), address(loanToken)), DEFAULT_LOAN_AMOUNT);

        vm.warp(scheduledEnd);
        uint256 borrowerBefore = loanToken.balanceOf(borrower);
        protocol.finalizeAuction(id);
        assertEq(protocol.getLoan(id).lender, lender);
        assertEq(protocol.getLoan(id).repaymentAmount, NORMAL_BID - DEFAULT_BID_STEP);
        assertEq(loanToken.balanceOf(borrower) - borrowerBefore, DEFAULT_LOAN_AMOUNT);
    }

    // ------------------------------------------------------------------------
    // Case 5 — option variant: the winner switches acceptance on inside the window
    // ------------------------------------------------------------------------

    function test_case5_optionVariant_acceptAtLastSecond() public {
        (uint256 id, RejectingReceiver r) = _floorVeto();
        uint256 end = _end(id);

        vm.warp(end + 2 days);
        vm.expectRevert(_rejected());
        protocol.finalizeAuction(id);

        // The winner keeps the choice open to the last second of the window, then accepts
        uint256 flip = end + FINALIZATION_WINDOW;
        vm.warp(flip);
        r.setAccepting(true);
        uint256 borrowerBefore = loanToken.balanceOf(borrower);
        vm.prank(thirdParty);
        protocol.finalizeAuction(id);

        LoanProtocol.Loan memory loan = protocol.getLoan(id);
        assertEq(uint8(loan.status), uint8(LoanProtocol.LoanStatus.ACTIVE));
        assertEq(loan.lender, address(r));
        assertEq(loan.loanAmount, DEFAULT_LOAN_AMOUNT, "principal");
        assertEq(loan.repaymentAmount, DEFAULT_LOAN_AMOUNT, "repayment (floor bid terms)");
        assertEq(loan.collateralAmount, DEFAULT_COLLATERAL);
        assertEq(loan.maturityTimestamp, flip + DEFAULT_LOAN_DURATION, "maturity runs from finalisation");
        assertEq(positionNFT.ownerOf(positionNFT.getLenderTokenId(id)), address(r));
        assertEq(loanToken.balanceOf(borrower) - borrowerBefore, DEFAULT_LOAN_AMOUNT);

        emit log("KI-5 case 5 (option variant)");
        emit log_named_uint("  floor bid / auctionEnd", end);
        emit log_named_uint("  acceptance switched on and finalised at", flip);
        emit log_named_uint("  seconds after auctionEnd", flip - end);
        emit log_named_uint("  loan maturity", loan.maturityTimestamp);
    }

    // ------------------------------------------------------------------------
    // Case 6 — non-receiver borrower (ERC-20 collateral)
    // ------------------------------------------------------------------------

    function test_case6_nonReceiverBorrower() public {
        NoReceiver b = new NoReceiver(address(this));
        collateralToken.mint(address(b), DEFAULT_COLLATERAL);
        b.exec(
            address(collateralToken), abi.encodeCall(TestMockERC20.approve, (address(protocol), type(uint256).max))
        );
        b.exec(
            address(protocol),
            abi.encodeCall(LoanProtocol.depositCollateral, (address(collateralToken), DEFAULT_COLLATERAL))
        );
        bytes memory ret = b.exec(
            address(protocol),
            abi.encodeCall(
                LoanProtocol.createAuction,
                (
                    address(collateralToken),
                    DEFAULT_COLLATERAL,
                    address(loanToken),
                    DEFAULT_LOAN_AMOUNT,
                    DEFAULT_MAX_REPAYMENT,
                    DEFAULT_LOAN_DURATION,
                    DEFAULT_AUCTION_DURATION,
                    DEFAULT_BID_STEP
                )
            )
        );
        uint256 id = abi.decode(ret, (uint256));
        assertEq(protocol.getCollateralBalance(address(b), address(collateralToken)), 0);

        uint256 lenderStart = loanToken.balanceOf(lender);
        vm.prank(lender);
        protocol.placeBid(id, DEFAULT_MAX_REPAYMENT);
        uint256 end = _end(id);
        vm.warp(end);

        // The borrower-position mint (first mint in finalizeAuction) reverts
        vm.prank(lender);
        vm.expectRevert(_invalidReceiver(address(b)));
        protocol.finalizeAuction(id);
        vm.warp(end + FINALIZATION_WINDOW);
        vm.expectRevert(_invalidReceiver(address(b)));
        protocol.finalizeAuction(id);
        _assertNoLoan(id);

        // After the window: collateral back to the internal balance and withdrawable (ERC-20, no hook)
        vm.warp(end + FINALIZATION_WINDOW + 1);
        b.exec(address(protocol), abi.encodeCall(LoanProtocol.claimExpiredAuction, (id)));
        assertEq(protocol.getCollateralBalance(address(b), address(collateralToken)), DEFAULT_COLLATERAL);
        b.exec(
            address(protocol),
            abi.encodeCall(LoanProtocol.withdrawCollateral, (address(collateralToken), DEFAULT_COLLATERAL))
        );
        assertEq(collateralToken.balanceOf(address(b)), DEFAULT_COLLATERAL, "collateral not withdrawn");

        vm.prank(lender);
        protocol.claimExpiredAuction(id);
        assertEq(loanToken.balanceOf(lender), lenderStart, "lender escrow");
    }

    // ------------------------------------------------------------------------
    // Case 7 — a pause during the window extends it by the pause duration
    // ------------------------------------------------------------------------

    function test_case7_pauseExtendsWindow() public {
        (uint256 id, RejectingReceiver r) = _floorVeto();
        uint256 end = _end(id);
        uint256 pauseLength = 2 days;

        vm.warp(end + 1 days);
        protocol.pause(); // this test contract is the protocol owner
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        protocol.finalizeAuction(id);
        vm.warp(end + 1 days + pauseLength);
        protocol.unpause();

        uint256 extendedLast = end + FINALIZATION_WINDOW + pauseLength;
        // Past the unextended deadline, finalisation is still attempted (and vetoed)
        vm.warp(end + FINALIZATION_WINDOW + 1);
        vm.expectRevert(_rejected());
        protocol.finalizeAuction(id);
        vm.warp(extendedLast);
        vm.expectRevert(_rejected());
        protocol.finalizeAuction(id);
        vm.expectRevert(LoanProtocol.FinalizationWindowActive.selector);
        r.exec(address(protocol), abi.encodeCall(LoanProtocol.claimExpiredAuction, (id)));

        vm.warp(extendedLast + 1);
        vm.expectRevert(LoanProtocol.FinalizationWindowExpired.selector);
        protocol.finalizeAuction(id);
        r.exec(address(protocol), abi.encodeCall(LoanProtocol.claimExpiredAuction, (id)));
        assertEq(loanToken.balanceOf(address(r)), DEFAULT_LOAN_AMOUNT);

        emit log("KI-5 case 7 (pause)");
        emit log_named_uint("  auctionEnd", end);
        emit log_named_uint("  pause length (s)", pauseLength);
        emit log_named_uint("  last vetoed finalisation second", extendedLast);
        emit log_named_uint("  veto length incl. pause (s)", extendedLast - end);
    }

    // ------------------------------------------------------------------------
    // Case 8 — control: EOA floor bid
    // ------------------------------------------------------------------------

    function test_case8_control_EOAFloorBid() public {
        uint256 id = _depositAndCreateAuction();
        uint256 borrowerBefore = loanToken.balanceOf(borrower);
        vm.prank(lender);
        protocol.placeBid(id, DEFAULT_LOAN_AMOUNT);
        assertEq(_end(id), block.timestamp);
        vm.prank(thirdParty);
        protocol.finalizeAuction(id);
        assertEq(protocol.getLoan(id).lender, lender);
        assertEq(positionNFT.ownerOf(positionNFT.getLenderTokenId(id)), lender);
        assertEq(positionNFT.ownerOf(positionNFT.getBorrowerTokenId(id)), borrower);
        assertEq(loanToken.balanceOf(borrower) - borrowerBefore, DEFAULT_LOAN_AMOUNT);
    }

    // ------------------------------------------------------------------------
    // Case 16 — DC-1 constants (LoanProtocol)
    // ------------------------------------------------------------------------

    function test_case16_DC1_constants_LoanProtocol() public view {
        assertEq(protocol.FINALIZATION_WINDOW(), 3 days);
        assertEq(protocol.MIN_AUCTION_DURATION(), 1 days);
        assertEq(protocol.MAX_AUCTION_DURATION(), 7 days);
    }
}

// ============================================================================
// KI-5 on NFTLoanProtocol (case 9), KI-6 (cases 10-15), DC-1 (case 16, NFTLoanProtocol)
// ============================================================================

contract SR4_ReceiverHooks_NFTLoanProtocol is NFTTestSetup, SR4Shared {
    SR4Collection internal coll;
    address internal thirdParty = makeAddr("sr4-third-party");
    address internal eoa = makeAddr("sr4-eoa");

    function setUp() public override {
        super.setUp();
        coll = new SR4Collection();
        vm.prank(borrower);
        coll.setApprovalForAll(address(nftProtocol), true);
        vm.prank(borrower);
        loanToken.approve(address(nftProtocol), type(uint256).max);
    }

    // ------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------

    function _end(uint256 id) internal view returns (uint256) {
        return nftProtocol.getAuction(id).auctionEnd;
    }

    function _graceEnd(uint256 id) internal view returns (uint256) {
        return nftProtocol.getLoan(id).maturityTimestamp + GRACE_PERIOD;
    }

    function _status(uint256 id) internal view returns (uint8) {
        return uint8(nftProtocol.getLoan(id).status);
    }

    function _approveUsdc(SR4ContractAccount who) internal {
        who.exec(address(loanToken), abi.encodeCall(MockERC20NFT.approve, (address(nftProtocol), type(uint256).max)));
    }

    function _create(address collection, uint256 tokenId) internal view returns (bytes memory) {
        return abi.encodeCall(
            NFTLoanProtocol.createAuction,
            (
                collection,
                tokenId,
                address(loanToken),
                DEFAULT_LOAN_AMOUNT,
                DEFAULT_MAX_REPAYMENT,
                DEFAULT_LOAN_DURATION,
                DEFAULT_AUCTION_DURATION,
                DEFAULT_BID_STEP
            )
        );
    }

    /// @dev Active loan on SR4Collection token `tokenId`: EOA borrower, EOA lender
    function _activeLoan(uint256 tokenId) internal returns (uint256 id) {
        coll.mint(borrower, tokenId);
        vm.prank(borrower);
        (bool ok, bytes memory ret) = address(nftProtocol).call(_create(address(coll), tokenId));
        require(ok, "createAuction failed");
        id = abi.decode(ret, (uint256));
        vm.prank(lender);
        nftProtocol.placeBid(id, DEFAULT_MAX_REPAYMENT);
        vm.warp(_end(id));
        nftProtocol.finalizeAuction(id);
        assertEq(_status(id), uint8(NFTLoanProtocol.LoanStatus.ACTIVE));
    }

    /// @dev V-01 set-up: a NoReceiver borrower owns `tokenId` (sent with transferFrom) and auctions it
    function _noReceiverBorrowerAuction(uint256 tokenId) internal returns (NoReceiver b, uint256 id) {
        b = new NoReceiver(address(this));
        coll.mint(eoa, tokenId);
        vm.prank(eoa);
        coll.transferFrom(eoa, address(b), tokenId);
        b.exec(address(coll), abi.encodeCall(IERC721.setApprovalForAll, (address(nftProtocol), true)));
        id = abi.decode(b.exec(address(nftProtocol), _create(address(coll), tokenId)), (uint256));
        assertEq(coll.ownerOf(tokenId), address(nftProtocol));
    }

    // ------------------------------------------------------------------------
    // Case 9 — KI-5 floor-bid veto on the NFT stack, EOA borrower
    // ------------------------------------------------------------------------

    function test_case9_nftStack_floorBidVeto() public {
        RejectingReceiver r = new RejectingReceiver(address(this));
        loanToken.mint(address(r), DEFAULT_LOAN_AMOUNT);
        _approveUsdc(r);

        uint256 id = _createNFTAuction();
        vm.prank(lender);
        nftProtocol.placeBid(id, DEFAULT_MAX_REPAYMENT);
        r.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.placeBid, (id, DEFAULT_LOAN_AMOUNT)));
        uint256 end = _end(id);
        assertEq(end, block.timestamp, "auctionEnd not collapsed");

        vm.prank(buyer);
        vm.expectRevert(NFTLoanProtocol.AuctionEnded.selector);
        nftProtocol.placeBid(id, DEFAULT_LOAN_AMOUNT);
        vm.prank(borrower);
        vm.expectRevert(NFTLoanProtocol.HasBids.selector);
        nftProtocol.cancelAuction(id);

        vm.prank(borrower);
        vm.expectRevert(_rejected());
        nftProtocol.finalizeAuction(id);
        vm.prank(lender);
        vm.expectRevert(_rejected());
        nftProtocol.finalizeAuction(id);
        vm.prank(thirdParty);
        vm.expectRevert(_rejected());
        nftProtocol.finalizeAuction(id);
        vm.warp(end + FINALIZATION_WINDOW);
        vm.expectRevert(_rejected());
        nftProtocol.finalizeAuction(id);
        assertEq(nftProtocol.getLoan(id).borrower, address(0), "loan exists");

        vm.warp(end + FINALIZATION_WINDOW + 1);
        r.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.claimExpiredAuction, (id)));
        assertEq(loanToken.balanceOf(address(r)), DEFAULT_LOAN_AMOUNT, "attacker escrow");
        uint256 lenderBefore = loanToken.balanceOf(lender);
        vm.prank(lender);
        nftProtocol.claimRefund(address(loanToken));
        assertEq(loanToken.balanceOf(lender) - lenderBefore, DEFAULT_LOAN_AMOUNT, "honest refund");
        vm.prank(borrower);
        nftProtocol.claimExpiredAuction(id);
        assertEq(mockNFT.ownerOf(DEFAULT_NFT_TOKEN_ID), borrower, "NFT not returned");
        assertEq(uint8(nftProtocol.getAuction(id).status), uint8(NFTLoanProtocol.AuctionStatus.EXPIRED));
    }

    // ------------------------------------------------------------------------
    // Case 10 — V-01: NoReceiver borrower, four paths
    // ------------------------------------------------------------------------

    /// @dev (a) cancel with no bids reverts; (d) the NFT stays in NFTLoanProtocol
    function test_case10a_V01_cancelReverts() public {
        (NoReceiver b, uint256 id) = _noReceiverBorrowerAuction(201);
        vm.expectRevert(_invalidReceiver(address(b)));
        b.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.cancelAuction, (id)));
        assertEq(coll.ownerOf(201), address(nftProtocol));
        assertEq(uint8(nftProtocol.getAuction(id).status), uint8(NFTLoanProtocol.AuctionStatus.OPEN));
    }

    /// @dev (b) no-bid finalisation reverts; after the window nothing can return the NFT: permanent
    function test_case10b_V01_noBidFinalize_permanent() public {
        (NoReceiver b, uint256 id) = _noReceiverBorrowerAuction(202);
        uint256 end = _end(id);
        vm.warp(end);
        vm.prank(thirdParty);
        vm.expectRevert(_invalidReceiver(address(b)));
        nftProtocol.finalizeAuction(id);

        vm.warp(end + FINALIZATION_WINDOW + 1);
        vm.expectRevert(NFTLoanProtocol.FinalizationWindowExpired.selector);
        nftProtocol.finalizeAuction(id);
        vm.expectRevert(NFTLoanProtocol.NoBids.selector);
        b.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.claimExpiredAuction, (id)));
        vm.expectRevert(_invalidReceiver(address(b)));
        b.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.cancelAuction, (id)));
        vm.prank(buyer);
        vm.expectRevert(NFTLoanProtocol.AuctionEnded.selector);
        nftProtocol.placeBid(id, DEFAULT_MAX_REPAYMENT);

        assertEq(coll.ownerOf(202), address(nftProtocol), "NFT left the protocol");
        assertEq(uint8(nftProtocol.getAuction(id).status), uint8(NFTLoanProtocol.AuctionStatus.OPEN));
    }

    /// @dev (c) with bids, finalisation reverts at the borrower-position mint; after the window the
    ///      lender recovers its escrow and the borrower branch reverts: permanent
    function test_case10c_V01_withBids_permanent() public {
        (NoReceiver b, uint256 id) = _noReceiverBorrowerAuction(203);
        uint256 lenderStart = loanToken.balanceOf(lender);
        vm.prank(lender);
        nftProtocol.placeBid(id, DEFAULT_MAX_REPAYMENT);
        uint256 end = _end(id);
        vm.warp(end);
        vm.prank(lender);
        vm.expectRevert(_invalidReceiver(address(b)));
        nftProtocol.finalizeAuction(id);
        assertEq(nftProtocol.getLoan(id).borrower, address(0));

        vm.warp(end + FINALIZATION_WINDOW + 1);
        vm.expectRevert(NFTLoanProtocol.FinalizationWindowExpired.selector);
        nftProtocol.finalizeAuction(id);
        vm.prank(lender);
        nftProtocol.claimExpiredAuction(id);
        assertEq(loanToken.balanceOf(lender), lenderStart, "lender escrow");

        vm.expectRevert(_invalidReceiver(address(b)));
        b.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.claimExpiredAuction, (id)));
        vm.expectRevert(NFTLoanProtocol.AuctionNotOpen.selector);
        b.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.cancelAuction, (id)));

        assertEq(coll.ownerOf(203), address(nftProtocol), "NFT left the protocol");
        assertEq(uint8(nftProtocol.getAuction(id).status), uint8(NFTLoanProtocol.AuctionStatus.EXPIRED));
    }

    // ------------------------------------------------------------------------
    // Cases 11-12 — F-S8: lender position held by a NoReceiver contract
    // ------------------------------------------------------------------------

    /// @dev Active loan; the original lender moves its position to a NoReceiver with plain transferFrom;
    ///      time moves to the end of the grace period
    function _fs8Setup(uint256 tokenId) internal returns (uint256 id, uint256 lenderTok, NoReceiver h) {
        id = _activeLoan(tokenId);
        lenderTok = nftPositionNFT.getLenderTokenId(id);
        h = new NoReceiver(address(this));
        vm.prank(lender);
        nftPositionNFT.transferFrom(lender, address(h), lenderTok);
        assertEq(nftPositionNFT.ownerOf(lenderTok), address(h));
        vm.warp(_graceEnd(id));
    }

    function test_case11_FS8_mechanism() public {
        (uint256 id,, NoReceiver h) = _fs8Setup(301);
        vm.expectRevert(_invalidReceiver(address(h)));
        h.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.claimCollateral, (id)));
        assertEq(_status(id), uint8(NFTLoanProtocol.LoanStatus.ACTIVE));
        assertEq(coll.ownerOf(301), address(nftProtocol));
    }

    /// @dev Must-pass: after markDefault the holder can still move the position out with
    ///      NFTPositionNFT.transferFrom, and the new holder claims
    function test_case12_FS8_premise_transferAfterMarkDefault() public {
        (uint256 id, uint256 lenderTok, NoReceiver h) = _fs8Setup(302);

        vm.prank(thirdParty);
        nftProtocol.markDefault(id);
        assertEq(_status(id), uint8(NFTLoanProtocol.LoanStatus.DEFAULTED));

        // The holder's own claim still reverts
        vm.expectRevert(_invalidReceiver(address(h)));
        h.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.claimCollateral, (id)));

        // The marketplace route is closed after default
        vm.expectRevert(NFTLoanProtocol.LoanNotActive.selector);
        h.exec(
            address(nftProtocol),
            abi.encodeCall(NFTLoanProtocol.listPosition, (id, "lender", address(loanToken), 1e6, 0))
        );

        // The plain ERC-721 transfer is not gated on loan status
        h.exec(address(nftPositionNFT), abi.encodeCall(IERC721.transferFrom, (address(h), eoa, lenderTok)));
        assertEq(nftPositionNFT.ownerOf(lenderTok), eoa, "transfer after markDefault failed");

        vm.prank(eoa);
        nftProtocol.claimCollateral(id);
        assertEq(coll.ownerOf(302), eoa, "collateral not received");
        assertEq(_status(id), uint8(NFTLoanProtocol.LoanStatus.DEFAULTED));
        assertFalse(nftPositionNFT.exists(lenderTok), "lender position not burned");
        assertFalse(nftPositionNFT.exists(nftPositionNFT.getBorrowerTokenId(id)), "borrower position not burned");
    }

    // ------------------------------------------------------------------------
    // Case 13 — F-S8 narrow case: a holder that can only call claimCollateral
    // ------------------------------------------------------------------------

    function test_case13_FS8_claimOnlyHolder_permanent() public {
        uint256 id = _activeLoan(303);
        uint256 lenderTok = nftPositionNFT.getLenderTokenId(id);
        ClaimOnlyHolder h = new ClaimOnlyHolder(nftProtocol);
        vm.prank(lender);
        nftPositionNFT.transferFrom(lender, address(h), lenderTok);

        vm.warp(_graceEnd(id));
        vm.expectRevert(_invalidReceiver(address(h)));
        h.claimCollateral(id);

        vm.prank(thirdParty);
        nftProtocol.markDefault(id);
        vm.expectRevert(_invalidReceiver(address(h)));
        h.claimCollateral(id);

        // Nobody else can claim: the claim is keyed to the position holder
        vm.prank(lender);
        vm.expectRevert(NFTLoanProtocol.Unauthorized.selector);
        nftProtocol.claimCollateral(id);
        vm.prank(borrower);
        vm.expectRevert(NFTLoanProtocol.LoanNotActive.selector);
        nftProtocol.repayLoan(id);

        vm.warp(_graceEnd(id) + 365 days);
        vm.expectRevert(_invalidReceiver(address(h)));
        h.claimCollateral(id);
        assertEq(nftPositionNFT.ownerOf(lenderTok), address(h));
        assertEq(coll.ownerOf(303), address(nftProtocol), "collateral moved");
    }

    // ------------------------------------------------------------------------
    // Case 14 — repay variant: borrower position held by a NoReceiver contract
    // ------------------------------------------------------------------------

    function _repaySetup(uint256 tokenId) internal returns (uint256 id, uint256 borrowerTok, NoReceiver h) {
        id = _activeLoan(tokenId);
        borrowerTok = nftPositionNFT.getBorrowerTokenId(id);
        h = new NoReceiver(address(this));
        vm.prank(borrower);
        nftPositionNFT.transferFrom(borrower, address(h), borrowerTok);
        loanToken.mint(address(h), DEFAULT_MAX_REPAYMENT);
        _approveUsdc(h);
    }

    function test_case14_repayVariant_holderMovesPositionAndRepays() public {
        (uint256 id, uint256 borrowerTok, NoReceiver h) = _repaySetup(304);
        uint256 lenderTok = nftPositionNFT.getLenderTokenId(id);
        uint256 lenderBefore = loanToken.balanceOf(lender);

        // repayLoan reverts at the collateral return (safeTransferFrom to msg.sender); all unwound
        vm.expectRevert(_invalidReceiver(address(h)));
        h.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.repayLoan, (id)));
        assertEq(loanToken.balanceOf(address(h)), DEFAULT_MAX_REPAYMENT, "holder paid");
        assertEq(loanToken.balanceOf(lender), lenderBefore, "lender received");
        assertEq(_status(id), uint8(NFTLoanProtocol.LoanStatus.ACTIVE));
        assertEq(nftPositionNFT.ownerOf(borrowerTok), address(h));
        assertEq(nftPositionNFT.ownerOf(lenderTok), lender);
        assertEq(coll.ownerOf(304), address(nftProtocol));

        // The holder moves the position to an EOA, which repays
        h.exec(address(nftPositionNFT), abi.encodeCall(IERC721.transferFrom, (address(h), eoa, borrowerTok)));
        loanToken.mint(eoa, DEFAULT_MAX_REPAYMENT);
        vm.startPrank(eoa);
        loanToken.approve(address(nftProtocol), type(uint256).max);
        nftProtocol.repayLoan(id);
        vm.stopPrank();
        assertEq(coll.ownerOf(304), eoa, "collateral not returned");
        assertEq(loanToken.balanceOf(lender) - lenderBefore, DEFAULT_MAX_REPAYMENT, "lender not repaid");
        assertEq(_status(id), uint8(NFTLoanProtocol.LoanStatus.REPAID));
    }

    /// @dev Case 14b: the holder does not act before the grace period ends; the lender claims
    function test_case14b_repayVariant_holderDoesNotAct_lenderClaims() public {
        (uint256 id,, NoReceiver h) = _repaySetup(305);
        vm.expectRevert(_invalidReceiver(address(h)));
        h.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.repayLoan, (id)));

        vm.warp(_graceEnd(id));
        vm.expectRevert(NFTLoanProtocol.GracePeriodExpired.selector);
        h.exec(address(nftProtocol), abi.encodeCall(NFTLoanProtocol.repayLoan, (id)));
        vm.prank(lender);
        nftProtocol.claimCollateral(id);
        assertEq(coll.ownerOf(305), lender, "lender did not receive collateral");
        assertEq(_status(id), uint8(NFTLoanProtocol.LoanStatus.DEFAULTED));
        assertEq(loanToken.balanceOf(address(h)), DEFAULT_MAX_REPAYMENT, "holder funds moved");
    }

    // ------------------------------------------------------------------------
    // Case 15 — controls
    // ------------------------------------------------------------------------

    function test_case15a_control_EOABorrowerCancels() public {
        coll.mint(borrower, 306);
        vm.prank(borrower);
        (bool ok, bytes memory ret) = address(nftProtocol).call(_create(address(coll), 306));
        require(ok, "createAuction failed");
        uint256 id = abi.decode(ret, (uint256));
        vm.prank(borrower);
        nftProtocol.cancelAuction(id);
        assertEq(coll.ownerOf(306), borrower);
    }

    function test_case15b_control_EOALenderClaims() public {
        uint256 id = _activeLoan(307);
        vm.warp(_graceEnd(id));
        vm.prank(lender);
        nftProtocol.claimCollateral(id);
        assertEq(coll.ownerOf(307), lender);
    }

    // ------------------------------------------------------------------------
    // Case 16 — DC-1 constants (NFTLoanProtocol)
    // ------------------------------------------------------------------------

    function test_case16_DC1_constants_NFTLoanProtocol() public view {
        assertEq(nftProtocol.FINALIZATION_WINDOW(), 3 days);
        assertEq(nftProtocol.MIN_AUCTION_DURATION(), 1 days);
        assertEq(nftProtocol.MAX_AUCTION_DURATION(), 7 days);
    }
}

// ============================================================================
// Case 17 — case 1 on an Arbitrum One fork against the live LoanProtocol proxy
// ============================================================================

interface ISR4ERC20 {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

contract SR4Fork_ReceiverHooks is SR4Shared {
    /// @dev Block the fork result was recorded at (see the SR4 runbook ledger, Phase 1)
    uint256 internal constant SR4_FORK_BLOCK = 527_140_000;

    address internal constant LIVE_LOAN_PROTOCOL = 0xFCDd6Ef75638D8D19ad634004C234Ad18751fEf2;
    address internal constant LIVE_POSITION_NFT = 0xAD6Edb72409605a51dc6C990A09829616178A8f4;
    address internal constant ARB_WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant ARB_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;

    uint256 internal constant COLLATERAL = 1e8;
    uint256 internal constant LOAN = 50_000e6;
    uint256 internal constant MAX_REPAY = 55_000e6;

    LoanProtocol internal lp = LoanProtocol(LIVE_LOAN_PROTOCOL);
    PositionNFT internal pnft = PositionNFT(LIVE_POSITION_NFT);

    address internal fBorrower = makeAddr("sr4-borrower");
    address internal fLender = makeAddr("sr4-lender");
    address internal fLender2 = makeAddr("sr4-lender2");
    address internal fThird = makeAddr("sr4-third-party");

    function setUp() public {
        string memory url = vm.envOr("ARB_RPC_URL", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        uint256 forkBlock = vm.envOr("SR4_FORK_BLOCK", SR4_FORK_BLOCK);
        vm.createSelectFork(url, forkBlock);
        assertEq(block.chainid, 42161);
        // On Arbitrum, block.number returns the L1 block; record the L2 fork block instead
        emit log_named_uint("Arbitrum One fork block", forkBlock);
        assertEq(address(lp.positionNFT()), LIVE_POSITION_NFT);
        assertFalse(lp.paused(), "live protocol paused");
    }

    function _usdc(address who) internal view returns (uint256) {
        return ISR4ERC20(ARB_USDC).balanceOf(who);
    }

    function _fundUsdc(address who, uint256 amount) internal {
        deal(ARB_USDC, who, _usdc(who) + amount);
    }

    function test_case17_fork_floorBidVeto() public {
        // Borrower: dealt WBTC, deposit and auction on the live proxy
        deal(ARB_WBTC, fBorrower, COLLATERAL);
        vm.startPrank(fBorrower);
        ISR4ERC20(ARB_WBTC).approve(LIVE_LOAN_PROTOCOL, type(uint256).max);
        lp.depositCollateral(ARB_WBTC, COLLATERAL);
        uint256 id = lp.createAuction(ARB_WBTC, COLLATERAL, ARB_USDC, LOAN, MAX_REPAY, 30 days, 1 days, 100e6);
        vm.stopPrank();

        // Honest first bid
        _fundUsdc(fLender, LOAN);
        vm.startPrank(fLender);
        ISR4ERC20(ARB_USDC).approve(LIVE_LOAN_PROTOCOL, type(uint256).max);
        lp.placeBid(id, MAX_REPAY);
        vm.stopPrank();

        // RejectingReceiver bids the floor
        RejectingReceiver r = new RejectingReceiver(address(this));
        _fundUsdc(address(r), LOAN);
        r.exec(ARB_USDC, abi.encodeCall(ISR4ERC20.approve, (LIVE_LOAN_PROTOCOL, type(uint256).max)));
        r.exec(LIVE_LOAN_PROTOCOL, abi.encodeCall(LoanProtocol.placeBid, (id, LOAN)));
        uint256 end = lp.getAuction(id).auctionEnd;
        assertEq(end, block.timestamp, "auctionEnd not collapsed");
        assertEq(lp.getAuction(id).currentBidder, address(r));

        _fundUsdc(fLender2, LOAN);
        vm.startPrank(fLender2);
        ISR4ERC20(ARB_USDC).approve(LIVE_LOAN_PROTOCOL, type(uint256).max);
        vm.expectRevert(LoanProtocol.AuctionEnded.selector);
        lp.placeBid(id, LOAN);
        vm.stopPrank();
        vm.prank(fBorrower);
        vm.expectRevert(LoanProtocol.HasBids.selector);
        lp.cancelAuction(id);

        vm.prank(fBorrower);
        vm.expectRevert(_rejected());
        lp.finalizeAuction(id);
        vm.prank(fLender);
        vm.expectRevert(_rejected());
        lp.finalizeAuction(id);
        vm.prank(fThird);
        vm.expectRevert(_rejected());
        lp.finalizeAuction(id);
        assertEq(lp.getLoan(id).borrower, address(0), "loan exists");
        assertFalse(pnft.exists(pnft.getLenderTokenId(id)), "lender position minted");

        // Window boundary and claims
        uint256 window = lp.FINALIZATION_WINDOW();
        vm.warp(end + window);
        vm.expectRevert(_rejected());
        lp.finalizeAuction(id);
        vm.expectRevert(LoanProtocol.FinalizationWindowActive.selector);
        r.exec(LIVE_LOAN_PROTOCOL, abi.encodeCall(LoanProtocol.claimExpiredAuction, (id)));

        vm.warp(end + window + 1);
        vm.expectRevert(LoanProtocol.FinalizationWindowExpired.selector);
        lp.finalizeAuction(id);
        r.exec(LIVE_LOAN_PROTOCOL, abi.encodeCall(LoanProtocol.claimExpiredAuction, (id)));
        assertEq(_usdc(address(r)), LOAN, "attacker escrow");
        vm.prank(fLender);
        lp.claimRefund(ARB_USDC);
        assertEq(_usdc(fLender), LOAN, "honest refund");
        vm.startPrank(fBorrower);
        lp.claimExpiredAuction(id);
        lp.withdrawCollateral(ARB_WBTC, COLLATERAL);
        vm.stopPrank();
        assertEq(ISR4ERC20(ARB_WBTC).balanceOf(fBorrower), COLLATERAL, "collateral not withdrawn");

        emit log_named_uint("  fork auction id", id);
        emit log_named_uint("  floor bid / auctionEnd timestamp", end);
    }
}
