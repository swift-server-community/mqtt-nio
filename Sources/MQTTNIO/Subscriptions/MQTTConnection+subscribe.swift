//
// This source file is part of the MQTTNIO project
// Copyright (c) 2020-2026 the MQTTNIO authors
//
// See LICENSE for license information
// SPDX-License-Identifier: Apache-2.0
//

extension MQTTConnection {
    /// Subscribe to a destination.
    ///
    /// The subscription is automatically unsubscribed when the `process` closure returns or throws.
    ///
    /// - Parameters:
    ///   - subscriptions: Array of ``MQTTSubscribeInfo`` defining the subscriptions.
    ///   - process: Closure where messages received from the subscription are processed.
    ///     The closure receives a ``MQTTSubscription`` `AsyncSequence` to listen for messages.
    @inlinable
    public nonisolated func subscribe<Value>(
        to subscriptions: [MQTTSubscribeInfo],
        process: (MQTTSubscription) async throws -> Value
    ) async throws -> Value {
        var (subscriptionInfo, stream) = try await self.subscribe(to: subscriptions.map { .init(topicFilter: $0.topicFilter, qos: $0.qos) })
        if let subAckPacket = subscriptionInfo.subAckPacket {
            stream.setSuback(.v3_1_1(.init(returnCodes: subAckPacket.reasons.compactMap { .init(rawValue: $0.rawValue) })))
        }
        let value: Value
        do {
            value = try await process(stream)
            try Task.checkCancellation()
        } catch {
            // call unsubscribe in unstructured Task to avoid it being cancelled
            _ = await Task {
                try await self.unsubscribe(id: subscriptionInfo.id)
            }.result
            throw error
        }
        // call unsubscribe in unstructured Task to avoid it being cancelled
        _ = try await Task {
            try await self.unsubscribe(id: subscriptionInfo.id)
        }.value
        return value
    }

    @usableFromInline
    func subscribe(
        to subscriptions: [MQTTSubscribeInfoV5],
        properties: MQTTProperties = .init()
    ) async throws -> (SubscriptionInfo, MQTTSubscription) {
        let (stream, streamContinuation) = MQTTSubscription.makeStream()
        if Task.isCancelled {
            throw MQTTError.cancelled
        }
        let packet = MQTTSubscribePacket(subscriptions: subscriptions, properties: properties, packetId: self.updatePacketId())
        let subscriptionInfo = try await withCheckedThrowingContinuation { continuation in
            self.channelHandler.subscribe(
                streamContinuation: streamContinuation,
                packet: packet,
                promise: .swift(continuation),
                requestID: Self.requestIDGenerator.next()
            )
        }
        return (subscriptionInfo, stream)
    }

    @usableFromInline
    func unsubscribe(id: UInt32, properties: MQTTProperties = .init()) async throws {
        try await withCheckedThrowingContinuation { continuation in
            self.channelHandler.unsubscribe(
                id: id,
                packetID: self.updatePacketId(),
                properties: properties,
                promise: .swift(continuation),
                requestID: Self.requestIDGenerator.next()
            )
        }
    }
}

extension MQTTConnection.V5 {
    /// Subscribe to a destination.
    ///
    /// The subscription is automatically unsubscribed when the `process` closure returns or throws.
    ///
    /// - Parameters:
    ///   - subscriptions: Array of ``MQTTSubscribeInfoV5`` defining the subscriptions.
    ///   - subscribeProperties: Properties to attach to the subscribe packet.
    ///   - unsubscribeProperties: Properties to attach to the unsubscribe packet.
    ///   - process: Closure where messages received from the subscription are processed.
    ///     The closure receives a ``MQTTSubscription`` `AsyncSequence` to listen for messages.
    @inlinable
    public nonisolated func subscribe<Value>(
        to subscriptions: [MQTTSubscribeInfoV5],
        subscribeProperties: MQTTProperties = .init(),
        unsubscribeProperties: MQTTProperties = .init(),
        process: (MQTTSubscription) async throws -> Value
    ) async throws -> Value {
        var (subscriptionInfo, stream) = try await self.connection.subscribe(to: subscriptions, properties: subscribeProperties)
        if let subAckPacket = subscriptionInfo.subAckPacket {
            stream.setSuback(.v5_0(MQTTSubackV5(reasons: subAckPacket.reasons, properties: subAckPacket.properties)))
        }
        let value: Value
        do {
            value = try await process(stream)
            try Task.checkCancellation()
        } catch {
            // call unsubscribe in unstructured Task to avoid it being cancelled
            _ = await Task {
                try await self.connection.unsubscribe(id: subscriptionInfo.id, properties: unsubscribeProperties)
            }.result
            throw error
        }
        // call unsubscribe in unstructured Task to avoid it being cancelled
        _ = try await Task {
            try await self.connection.unsubscribe(id: subscriptionInfo.id, properties: unsubscribeProperties)
        }.value
        return value
    }
}
