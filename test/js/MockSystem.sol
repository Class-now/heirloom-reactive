// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IReactive } from 'reactive-lib/interfaces/IReactive.sol';
import { ISystemContract } from 'reactive-lib/interfaces/ISystemContract.sol';

/// Test stand-in for Reactive's system contract at 0x8888…8888. Its runtime code is placed at that
/// address in the test chain. It records subscriptions and callback requests as events (the relay
/// in loop.test.mjs reads them) and delivers log records to react() with msg.sender == SYSTEM.
contract MockSystem {
    event Subscribed(address indexed rc, uint256 chainId, address contract_, uint256 topic0, uint256 topic1);
    event Unsubscribed(address indexed rc, uint256 chainId, address contract_, uint256 topic0, uint256 topic1);
    event CallbackRequest(uint256 indexed chainId, address indexed sender, address indexed recipient, uint64 gasLimit, bytes payload);

    receive() external payable {}

    function debt(address) external pure returns (uint256) { return 0; }

    function subscribe(uint256 c, address a, uint256 t0, uint256 t1, uint256, uint256) external {
        emit Subscribed(msg.sender, c, a, t0, t1);
    }

    function unsubscribe(uint256 c, address a, uint256 t0, uint256 t1, uint256, uint256) external {
        emit Unsubscribed(msg.sender, c, a, t0, t1);
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory c) external { // forge-lint: disable-line(mixed-case-function)
        emit CallbackRequest(c.chainId, msg.sender, c.recipient, c.gasLimit, c.payload);
    }

    function deliver(IReactive rc, IReactive.LogRecord calldata log) external {
        rc.react(log);
    }
}
