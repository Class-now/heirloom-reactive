// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import 'reactive-lib/abstract-base/AbstractReactive.sol';

/// @title HeirloomReactive
/// @notice The engine of Heirloom. Runs on Reactive Network and keeps the clock for every will in
///         HeirloomVault: it tracks each owner's last sign of life, follows the owner's token
///         transfers anywhere on the origin chain, and on a CRON tick sends the warning and, later,
///         the release. Nothing on the origin chain polls, and no keeper is involved.
/// @dev    Two instances of this contract exist: the Reactive Network (RN) copy, which owns the
///         subscriptions, and the ReactVM (RVM) copy, which receives logs in react() and holds the
///         tracking state. The RVM asks the RN copy to add or drop the per-owner Transfer
///         subscription through a callback to itself (the pattern of Reactive's approval-magic demo).
contract HeirloomReactive is AbstractReactive {
    // keccak256 of the vault's events (checked by the tests)
    uint256 internal constant WILL_CREATED = uint256(keccak256('WillCreated(address,address,uint64,uint256)'));
    uint256 internal constant WILL_UPDATED = uint256(keccak256('WillUpdated(address,address,uint64)'));
    uint256 internal constant HEARTBEAT = uint256(keccak256('Heartbeat(address,uint64)'));
    uint256 internal constant WILL_CANCELLED = uint256(keccak256('WillCancelled(address,uint256)'));
    uint256 internal constant RELEASED = uint256(keccak256('Released(address,address,uint256)'));
    uint256 internal constant ACTIVITY_RECORDED = uint256(keccak256('ActivityRecorded(address,uint64)'));
    /// ERC-20 and ERC-721 share this topic 0, with `from` as topic 1.
    uint256 internal constant TRANSFER = uint256(keccak256('Transfer(address,address,uint256)'));

    uint64 internal constant CALLBACK_GAS = 400_000;
    uint64 internal constant SELF_GAS = 300_000;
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
    address public immutable vault;
    uint256 public immutable cronTopic;
    uint256 public immutable reactiveChainId;
    address private immutable deployer;

    // RVM state
    mapping(address => Tracked) public tracked;
    address[] public owners;
    uint256 public cursor;

    event Tracking(address indexed owner, uint64 window);
    event Seen(address indexed owner, uint64 at, uint256 source);
    event Dropped(address indexed owner);

    constructor(uint256 originChainId_, address vault_, uint256 cronTopic_) payable {
        originChainId = originChainId_;
        vault = vault_;
        cronTopic = cronTopic_;
        reactiveChainId = block.chainid;
        deployer = msg.sender;
        if (!vm) {
            service.subscribe(originChainId_, vault_, WILL_CREATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(originChainId_, vault_, WILL_UPDATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(originChainId_, vault_, HEARTBEAT, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(originChainId_, vault_, WILL_CANCELLED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(originChainId_, vault_, RELEASED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(reactiveChainId, address(service), cronTopic_, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
    }

    // ------------------------------------------------------------------ RN side (self-callbacks)

    modifier selfCallbackOnly(address rvm) {
        require(msg.sender == address(service), 'Callback only');
        require(rvm == deployer, 'Wrong RVM id');
        _;
    }

    /// Follow every token transfer the owner sends on the origin chain, from any contract.
    function watchOwner(address rvm, address owner) external rnOnly selfCallbackOnly(rvm) {
        service.subscribe(originChainId, address(0), TRANSFER, uint256(uint160(owner)), REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function unwatchOwner(address rvm, address owner) external rnOnly selfCallbackOnly(rvm) {
        service.unsubscribe(originChainId, address(0), TRANSFER, uint256(uint160(owner)), REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    // ------------------------------------------------------------------ RVM side

    function react(LogRecord calldata log) external vmOnly {
        if (log.topic_0 == cronTopic && log._contract == address(service)) {
            _tick();
            return;
        }
        if (log.chain_id != originChainId) return;

        if (log._contract == vault) {
            address owner = address(uint160(log.topic_1));
            if (log.topic_0 == WILL_CREATED) {
                (uint64 window,) = abi.decode(log.data, (uint64, uint256));
                _track(owner, window);
            } else if (log.topic_0 == WILL_UPDATED) {
                (uint64 window) = abi.decode(log.data, (uint64));
                Tracked storage t = tracked[owner];
                if (t.stage != Stage.None) t.window = window;
                _seen(owner, log.topic_0, true);
            } else if (log.topic_0 == HEARTBEAT) {
                _seen(owner, log.topic_0, true);
            } else if (log.topic_0 == WILL_CANCELLED || log.topic_0 == RELEASED) {
                _drop(owner);
            }
            return;
        }

        if (log.topic_0 == TRANSFER) {
            // A transfer from a watched owner, on any token contract.
            _seen(address(uint160(log.topic_1)), uint256(uint160(log._contract)), false);
        }
    }

    function ownersCount() external view returns (uint256) {
        return owners.length;
    }

    // ------------------------------------------------------------------ internals (RVM)

    function _track(address owner, uint64 window) internal {
        Tracked storage t = tracked[owner];
        uint64 now_ = uint64(block.timestamp);
        if (t.stage == Stage.None) {
            t.index = uint32(owners.length);
            owners.push(owner);
            emit Callback(reactiveChainId, address(this), SELF_GAS,
                abi.encodeWithSignature('watchOwner(address,address)', address(0), owner));
        }
        t.window = window;
        t.lastSeen = now_;
        t.lastSynced = now_;
        t.lastTry = 0;
        t.stage = Stage.Active;
        emit Tracking(owner, window);
    }

    /// @param onVault true when the vault itself already updated its clock (no callback needed).
    function _seen(address owner, uint256 source, bool onVault) internal {
        Tracked storage t = tracked[owner];
        if (t.stage == Stage.None) return;
        uint64 now_ = uint64(block.timestamp);
        t.lastSeen = now_;
        emit Seen(owner, now_, source);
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
            emit Callback(originChainId, vault, CALLBACK_GAS,
                abi.encodeWithSignature('recordActivity(address,address,uint64)', address(0), owner, now_));
        }
    }

    function _tick() internal {
        uint256 n = owners.length;
        if (n == 0) return;
        uint256 steps = n < SCAN_PER_TICK ? n : SCAN_PER_TICK;
        uint256 c = cursor % n;
        uint64 now_ = uint64(block.timestamp);
        for (uint256 i = 0; i < steps; i++) {
            address owner = owners[c];
            Tracked storage t = tracked[owner];
            // The vault only knows activity up to lastSynced; release is judged on what the
            // vault can verify, warning on what we know.
            if (t.stage == Stage.Active && now_ >= t.lastSeen + (t.window * WARN_AT_PCT) / 100) {
                if (t.lastSynced < t.lastSeen) {
                    t.lastSynced = t.lastSeen;
                    emit Callback(originChainId, vault, CALLBACK_GAS,
                        abi.encodeWithSignature('recordActivity(address,address,uint64)', address(0), owner, t.lastSeen));
                }
                t.stage = Stage.Warned;
                emit Callback(originChainId, vault, CALLBACK_GAS,
                    abi.encodeWithSignature('warn(address,address)', address(0), owner));
            } else if (t.stage == Stage.Warned && now_ >= t.lastSeen + t.window
                && (t.lastTry == 0 || now_ - t.lastTry >= t.window / 4)) {
                // Stays Warned until the vault's Released event drops the will, so a release
                // the vault skipped or that failed is asked for again.
                t.lastTry = now_;
                emit Callback(originChainId, vault, CALLBACK_GAS,
                    abi.encodeWithSignature('release(address,address)', address(0), owner));
            }
            c = (c + 1) % n;
        }
        cursor = c;
    }

    function _drop(address owner) internal {
        Tracked storage t = tracked[owner];
        if (t.stage == Stage.None) return;
        uint32 i = t.index;
        address last = owners[owners.length - 1];
        owners[i] = last;
        tracked[last].index = i;
        owners.pop();
        delete tracked[owner];
        emit Dropped(owner);
        emit Callback(reactiveChainId, address(this), SELF_GAS,
            abi.encodeWithSignature('unwatchOwner(address,address)', address(0), owner));
    }
}
