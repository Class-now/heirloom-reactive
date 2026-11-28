// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from 'reactive-lib/interfaces/ISystemContract.sol';
import { IReactive } from 'reactive-lib/interfaces/IReactive.sol';
import { AbstractReactive } from 'reactive-lib/base/AbstractReactive.sol';

/// @title HeirloomReactive
/// @notice The engine of Heirloom. Runs on Reactive Network and keeps the clock for every will in
///         HeirloomVault: it tracks each owner's last sign of life, follows the owner's token
///         transfers anywhere on the origin chain, and on a CRON tick sends the warning and, later,
///         the release. Nothing on the origin chain polls, and no keeper is involved.
/// @dev    Written for Reactive's omni model (reactive-lib-omni): react() runs on Reactive Network
///         itself, called by the system contract, so it changes its own subscriptions directly.
///         The CRON subscription is only held while at least one will is tracked, because CRON
///         ticks are billed whether or not there is work to do.
contract HeirloomReactive is AbstractReactive {
    // keccak256 of the vault's events (checked by the tests)
    uint256 internal constant WILL_CREATED = uint256(keccak256('WillCreated(address,address,uint64,uint256)'));
    uint256 internal constant WILL_UPDATED = uint256(keccak256('WillUpdated(address,address,uint64)'));
    uint256 internal constant HEARTBEAT = uint256(keccak256('Heartbeat(address,uint64)'));
    uint256 internal constant WILL_CANCELLED = uint256(keccak256('WillCancelled(address,uint256)'));
    uint256 internal constant RELEASED = uint256(keccak256('Released(address,address,uint256)'));
    /// ERC-20 and ERC-721 share this topic 0, with `from` as topic 1.
    uint256 internal constant TRANSFER = uint256(keccak256('Transfer(address,address,uint256)'));
    /// Source of the network's CRON events.
    address internal constant CRON_SOURCE = 0x0000000000000000000000000000000000fffFfF;

    /// Measured on Sepolia (Nov 2026): release() needs about 250k gas there, and the proxy keeps
    /// part of the limit for its own accounting, so 400k was not enough.
    uint64 internal constant CALLBACK_GAS = 1_000_000;
    /// Wills checked per CRON tick. The cursor rotates, so any number of wills is covered.
    uint256 public constant SCAN_PER_TICK = 20;
    /// Warn when this share of the window has passed in silence (percent).
    uint64 public constant WARN_AT_PCT = 80;

    enum Stage { None, Active, Warned }

    struct Tracked {
        uint64 window;
        uint64 lastSeen;    // last sign of life seen by this contract
        uint64 lastSynced;  // last lastSeen pushed to the vault with recordActivity
        uint64 lastTry;     // last release request (retried if the vault did not release)
        Stage stage;
        uint32 index;       // position in `owners`
    }

    uint256 public immutable originChainId;
    uint256 public immutable cronTopic;
    address public immutable owner;
    /// Set once, after the vault is deployed with this contract's address (Reactive's documented
    /// deployment order: reactive contract, then callback contract, then the setter).
    address public vault;

    mapping(address => Tracked) public tracked;
    address[] public owners;
    uint256 public cursor;

    event VaultSet(address vault);
    event Tracking(address indexed owner, uint64 window);
    event Seen(address indexed owner, uint64 at, uint256 source);
    event Dropped(address indexed owner);
    event Clock(bool running);

    error OnlyOwner();
    error VaultAlreadySet();

    constructor(uint256 originChainId_, uint256 cronTopic_) payable {
        originChainId = originChainId_;
        cronTopic = cronTopic_;
        owner = msg.sender;
    }

    /// Binds the vault and subscribes to its events. Callable once, by the deployer.
    function setVault(address vault_) external {
        if (msg.sender != owner) revert OnlyOwner();
        if (vault != address(0)) revert VaultAlreadySet();
        vault = vault_;
        SYSTEM.subscribe(originChainId, vault_, WILL_CREATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId, vault_, WILL_UPDATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId, vault_, HEARTBEAT, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId, vault_, WILL_CANCELLED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId, vault_, RELEASED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit VaultSet(vault_);
    }

    /// Lets anyone settle this contract's debt from its own balance and restart it.
    function coverDebt() external {
        _coverDebt();
    }

    /// @inheritdoc IReactive
    function react(LogRecord calldata log) external onlySystem {
        if (log.contractAddress == CRON_SOURCE && log.topic0 == cronTopic) {
            _tick();
            return;
        }
        if (log.chainId != originChainId) return;

        if (log.contractAddress == vault) {
            address who = address(uint160(log.topic1));
            if (log.topic0 == WILL_CREATED) {
                (uint64 window,) = abi.decode(log.data, (uint64, uint256));
                _track(who, window);
            } else if (log.topic0 == WILL_UPDATED) {
                (uint64 window) = abi.decode(log.data, (uint64));
                Tracked storage t = tracked[who];
                if (t.stage != Stage.None) t.window = window;
                _seen(who, log.topic0, true);
            } else if (log.topic0 == HEARTBEAT) {
                _seen(who, log.topic0, true);
            } else if (log.topic0 == WILL_CANCELLED || log.topic0 == RELEASED) {
                _drop(who);
            }
            return;
        }

        if (log.topic0 == TRANSFER && log.opCode >= 3) {
            // A transfer from a watched owner, on any token contract.
            _seen(address(uint160(log.topic1)), uint256(uint160(log.contractAddress)), false);
        }
    }

    function ownersCount() external view returns (uint256) {
        return owners.length;
    }

    // ------------------------------------------------------------------ internals

    function _track(address who, uint64 window) internal {
        Tracked storage t = tracked[who];
        uint64 now_ = uint64(block.timestamp);
        if (t.stage == Stage.None) {
            t.index = uint32(owners.length);
            owners.push(who);
            // Follow every token transfer the owner sends on the origin chain, from any contract.
            SYSTEM.subscribe(originChainId, address(0), TRANSFER, uint256(uint160(who)), REACTIVE_IGNORE, REACTIVE_IGNORE);
            if (owners.length == 1) _clock(true);
        }
        t.window = window;
        t.lastSeen = now_;
        t.lastSynced = now_;
        t.lastTry = 0;
        t.stage = Stage.Active;
        emit Tracking(who, window);
    }

    /// @param onVault true when the vault itself already updated its clock (no callback needed).
    function _seen(address who, uint256 source, bool onVault) internal {
        Tracked storage t = tracked[who];
        if (t.stage == Stage.None) return;
        uint64 now_ = uint64(block.timestamp);
        t.lastSeen = now_;
        emit Seen(who, now_, source);
        t.lastTry = 0;
        if (onVault) {
            t.lastSynced = now_;
            t.stage = Stage.Active;
            return;
        }
        // Outside activity: tell the vault when it matters (a warned will must revive at once),
        // otherwise at most once per quarter window to keep callback costs bounded.
        if (t.stage == Stage.Warned || now_ - t.lastSynced >= t.window / 4) {
            t.lastSynced = now_;
            t.stage = Stage.Active;
            _callback(abi.encodeWithSignature('recordActivity(address,address,uint64)', address(0), who, now_));
        }
    }

    function _tick() internal {
        uint256 n = owners.length;
        if (n == 0) return;
        uint256 steps = n < SCAN_PER_TICK ? n : SCAN_PER_TICK;
        uint256 c = cursor % n;
        uint64 now_ = uint64(block.timestamp);
        for (uint256 i = 0; i < steps; i++) {
            address who = owners[c];
            Tracked storage t = tracked[who];
            // The vault only knows activity up to lastSynced; release is judged on what the
            // vault can verify, warning on what we know.
            if (t.stage == Stage.Active && now_ >= t.lastSeen + (t.window * WARN_AT_PCT) / 100) {
                if (t.lastSynced < t.lastSeen) {
                    t.lastSynced = t.lastSeen;
                    _callback(abi.encodeWithSignature('recordActivity(address,address,uint64)', address(0), who, t.lastSeen));
                }
                t.stage = Stage.Warned;
                _callback(abi.encodeWithSignature('warn(address,address)', address(0), who));
            } else if (t.stage == Stage.Warned && now_ >= t.lastSeen + t.window
                && (t.lastTry == 0 || now_ - t.lastTry >= t.window / 4)) {
                // Stays Warned until the vault's Released event drops the will, so a release
                // the vault skipped or that failed is asked for again.
                t.lastTry = now_;
                _callback(abi.encodeWithSignature('release(address,address)', address(0), who));
            }
            c = (c + 1) % n;
        }
        cursor = c;
    }

    function _drop(address who) internal {
        Tracked storage t = tracked[who];
        if (t.stage == Stage.None) return;
        uint32 i = t.index;
        address last = owners[owners.length - 1];
        owners[i] = last;
        tracked[last].index = i;
        owners.pop();
        delete tracked[who];
        SYSTEM.unsubscribe(originChainId, address(0), TRANSFER, uint256(uint160(who)), REACTIVE_IGNORE, REACTIVE_IGNORE);
        if (owners.length == 0) _clock(false);
        emit Dropped(who);
    }

    /// CRON is billed on every tick, so it runs only while there is a will to watch.
    function _clock(bool on) internal {
        if (on) SYSTEM.subscribe(block.chainid, CRON_SOURCE, cronTopic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        else SYSTEM.unsubscribe(block.chainid, CRON_SOURCE, cronTopic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit Clock(on);
    }

    /// The first argument of every payload is a placeholder that Reactive overwrites with this
    /// contract's address, which the vault checks.
    function _callback(bytes memory payload) internal {
        SYSTEM.requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0({
            chainId: originChainId,
            recipient: vault,
            gasLimit: CALLBACK_GAS,
            payload: payload
        }));
    }
}
