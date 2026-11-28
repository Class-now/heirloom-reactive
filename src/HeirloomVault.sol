// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from 'reactive-lib/interfaces/IPayable.sol';
import { AbstractCallback } from 'reactive-lib/base/AbstractCallback.sol';

/// @title HeirloomVault
/// @notice A dead man's switch for ETH. An owner locks ETH for an heir and picks an inactivity
///         window. If the owner shows no sign of life for that long, the ETH goes to the heir.
///         The vault never needs a keeper, a bot or the heir to show up: HeirloomReactive on
///         Reactive Network watches the owner and calls back into this contract.
/// @dev    "Sign of life" is anything the owner does that Reactive can see: a ping() here, any
///         ERC-20 / ERC-721 transfer sent from the owner's address on this chain, or any change
///         to the will. The reactive contract relays outside activity with recordActivity(), so
///         the vault's own clock stays a safe lower bound: release() re-checks it on-chain.
/// Holds the heirs' ETH apart from the vault's own balance. The vault's balance pays Reactive's
/// callback fees through AbstractPayer.pay() (the proxy draws on it automatically); keeping wills here means no fee can ever be
/// taken out of an inheritance.
contract HeirloomEscrow {
    address public immutable vault;

    constructor() { vault = msg.sender; }

    receive() external payable { require(msg.sender == vault, 'vault only'); }

    function send(address payable to, uint256 amount) external {
        require(msg.sender == vault, 'vault only');
        (bool ok,) = to.call{value: amount}('');
        require(ok, 'ETH transfer failed');
    }
}

contract HeirloomVault is AbstractCallback {
    enum Stage { None, Active, Warned, Released }

    struct Will {
        address heir;
        uint64 window;     // seconds of silence before release
        uint64 lastSeen;   // last sign of life known to this chain
        Stage stage;
        uint256 balance;
    }

    /// Smallest window the vault accepts. Low so a judge can watch a full cycle in minutes;
    /// a real deployment would set days or months.
    uint64 public immutable minWindow;

    HeirloomEscrow public immutable escrow;

    mapping(address => Will) public wills;

    event WillCreated(address indexed owner, address indexed heir, uint64 window, uint256 amount);
    event WillUpdated(address indexed owner, address indexed heir, uint64 window);
    event Deposited(address indexed owner, uint256 amount, uint256 balance);
    event Heartbeat(address indexed owner, uint64 at);
    event WillCancelled(address indexed owner, uint256 refunded);
    event ActivityRecorded(address indexed owner, uint64 seenAt);
    event InactivityWarning(address indexed owner, address indexed heir, uint64 releaseAt);
    event Revived(address indexed owner, uint64 seenAt);
    event Released(address indexed owner, address indexed heir, uint256 amount);
    event ReleaseSkipped(address indexed owner, uint64 releaseAt);

    error NoWill();
    error WillExists();
    error BadHeir();
    error WindowTooShort();
    error NothingToRelease();

    /// @param callbackProxy Reactive's callback proxy on this chain (pays for and delivers callbacks).
    /// @param reactive     The HeirloomReactive contract on Reactive Network, the only accepted sender.
    constructor(IPayable callbackProxy, address reactive, uint64 minWindow_)
        AbstractCallback(callbackProxy, reactive) payable
    {
        minWindow = minWindow_;
        escrow = new HeirloomEscrow();
    }

    // ------------------------------------------------------------------ owner actions

    function createWill(address heir, uint64 window) external payable {
        Will storage w = wills[msg.sender];
        if (w.stage == Stage.Active || w.stage == Stage.Warned) revert WillExists();
        if (heir == address(0) || heir == msg.sender) revert BadHeir();
        if (window < minWindow) revert WindowTooShort();
        wills[msg.sender] = Will(heir, window, uint64(block.timestamp), Stage.Active, msg.value);
        _lock(msg.value);
        emit WillCreated(msg.sender, heir, window, msg.value);
    }

    function updateWill(address heir, uint64 window) external {
        Will storage w = _live(msg.sender);
        if (heir == address(0) || heir == msg.sender) revert BadHeir();
        if (window < minWindow) revert WindowTooShort();
        w.heir = heir;
        w.window = window;
        _seen(msg.sender, w);
        emit WillUpdated(msg.sender, heir, window);
    }

    function deposit() external payable {
        Will storage w = _live(msg.sender);
        w.balance += msg.value;
        _lock(msg.value);
        _seen(msg.sender, w);
        emit Deposited(msg.sender, msg.value, w.balance);
    }

    /// Cheapest proof of life. Also the one to use if the owner only ever moves plain ETH,
    /// which emits no event Reactive could watch.
    function ping() external {
        Will storage w = _live(msg.sender);
        _seen(msg.sender, w);
    }

    function cancel() external {
        Will storage w = _live(msg.sender);
        uint256 amount = w.balance;
        delete wills[msg.sender];
        emit WillCancelled(msg.sender, amount);
        _send(payable(msg.sender), amount);
    }

    // ------------------------------------------------------------------ Reactive callbacks
    // The first argument is overwritten by Reactive with the address of the reactive contract
    // that asked for the callback. onlyCallbackSender accepts only our own HeirloomReactive;
    // onlyServiceProvider accepts only the chain's callback proxy.

    /// Activity seen outside the vault (an ERC-20/721 transfer from the owner).
    function recordActivity(address sender, address owner, uint64 seenAt)
        external onlyServiceProvider onlyCallbackSender(sender)
    {
        Will storage w = wills[owner];
        if (w.stage != Stage.Active && w.stage != Stage.Warned) return;
        if (seenAt > block.timestamp) seenAt = uint64(block.timestamp);
        if (seenAt <= w.lastSeen) return;
        w.lastSeen = seenAt;
        emit ActivityRecorded(owner, seenAt);
        if (w.stage == Stage.Warned) {
            w.stage = Stage.Active;
            emit Revived(owner, seenAt);
        }
    }

    function warn(address sender, address owner) external onlyServiceProvider onlyCallbackSender(sender) {
        Will storage w = wills[owner];
        if (w.stage != Stage.Active) return;
        w.stage = Stage.Warned;
        emit InactivityWarning(owner, w.heir, w.lastSeen + w.window);
    }

    function release(address sender, address owner) external onlyServiceProvider onlyCallbackSender(sender) {
        Will storage w = wills[owner];
        if (w.stage != Stage.Active && w.stage != Stage.Warned) revert NothingToRelease();
        uint64 dueAt = w.lastSeen + w.window;
        // Defence in depth: even a wrong or replayed callback cannot release early.
        if (block.timestamp < dueAt) {
            emit ReleaseSkipped(owner, dueAt);
            return;
        }
        address heir = w.heir;
        uint256 amount = w.balance;
        w.balance = 0;
        w.stage = Stage.Released;
        emit Released(owner, heir, amount);
        _send(payable(heir), amount);
    }

    /// Lets anyone settle the vault's callback debt from its fee balance (never from the escrow).
    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------ views

    function releaseAt(address owner) external view returns (uint64) {
        Will storage w = wills[owner];
        return w.lastSeen + w.window;
    }

    // ------------------------------------------------------------------ internals

    function _live(address owner) private view returns (Will storage w) {
        w = wills[owner];
        if (w.stage != Stage.Active && w.stage != Stage.Warned) revert NoWill();
    }

    function _seen(address owner, Will storage w) private {
        w.lastSeen = uint64(block.timestamp);
        if (w.stage == Stage.Warned) {
            w.stage = Stage.Active;
            emit Revived(owner, uint64(block.timestamp));
        }
        emit Heartbeat(owner, uint64(block.timestamp));
    }

    function _lock(uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = payable(address(escrow)).call{value: amount}('');
        require(ok, 'escrow deposit failed');
    }

    function _send(address payable to, uint256 amount) private {
        if (amount == 0) return;
        escrow.send(to, amount);
    }
}
