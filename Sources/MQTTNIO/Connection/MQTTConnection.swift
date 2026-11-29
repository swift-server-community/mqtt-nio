//
// This source file is part of the MQTTNIO project
// Copyright (c) 2020-2026 the MQTTNIO authors
//
// See LICENSE for license information
// SPDX-License-Identifier: Apache-2.0
//

public import Logging
public import NIOCore
import NIOHTTP1
import NIOHTTPTypesHTTP1
public import NIOPosix
import NIOWebSocket
import Synchronization

#if DistributedTracing
public import Tracing
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Network)
import Network
import NIOTransportServices
#endif
#if os(macOS) || os(Linux) || os(Android)
import NIOSSL
#endif

/// A single connection to an MQTT server.
public final actor MQTTConnection: Sendable {
    nonisolated public let unownedExecutor: UnownedSerialExecutor

    /// Request ID generator
    @usableFromInline
    static let requestIDGenerator: IDGenerator = .init()
    /// Logger used by connection
    let logger: Logger
    let channel: any Channel
    let channelHandler: MQTTChannelHandler
    let configuration: MQTTConnectionConfiguration
    let globalPacketId = Atomic<UInt16>(1)
    let isClosed: Atomic<Bool>
    #if DistributedTracing
    @usableFromInline
    let tracer: (any Tracer)?
    @usableFromInline
    let commonPublishSpanAttributes: SpanAttributes
    @usableFromInline
    let commonSubscribeSpanAttributes: SpanAttributes
    #endif

    var connectionParameters = ConnectionParameters()

    /// Initialize connection
    init(
        channel: any Channel,
        channelHandler: MQTTChannelHandler,
        configuration: MQTTConnectionConfiguration,
        address: MQTTServerAddress?,
        logger: Logger
    ) {
        self.unownedExecutor = channel.eventLoop.executor.asUnownedSerialExecutor()
        self.channel = channel
        self.channelHandler = channelHandler
        self.configuration = configuration
        self.logger = logger
        #if DistributedTracing
        self.tracer = configuration.tracing.tracer
        self.commonPublishSpanAttributes = Self.createCommonPublishSpanAttributes(address: address, configuration: configuration, channel: channel)
        self.commonSubscribeSpanAttributes = Self.createCommonSubscribeSpanAttributes(
            address: address,
            configuration: configuration,
            channel: channel
        )
        #endif
        self.isClosed = .init(false)
    }

    /// Connect to MQTT server with a clean session and run operations using the connection and then close it.
    ///
    /// `CONNECT` and `DISCONNECT` packets are sent automatically, respectively before and after the `operation` closure is executed.
    /// `DISCONNECT` is sent even if `operation` throws an error.
    /// If you establish a MQTT v5.0 connection (see <doc:mqttnio-v5>), you can define ``MQTTProperties``
    /// to be sent with the `CONNECT` and `DISCONNECT` packets in the ``MQTTConnectionConfiguration/versionConfiguration``.
    ///
    /// - Parameters:
    ///   - address: Internet address of the MQTT server.
    ///   - configuration: Configuration of the MQTT connection.
    ///   - identifier: Client identifier for the server. This must be unique.
    ///   - eventLoop: EventLoop to run the connection on.
    ///   - logger: Logger to use for the connection. Defaults to the current task-local logger.
    ///   - operation: Closure handling the MQTT connection.
    ///     The closure receives the ``MQTTConnection``
    /// - Returns: Value returned from the operation closure.
    public static func withConnection<Value>(
        address: MQTTServerAddress,
        configuration: MQTTConnectionConfiguration = .init(),
        identifier: String = "",
        eventLoop: any EventLoop = MultiThreadedEventLoopGroup.singleton.any(),
        logger: Logger = Logger.current,
        operation: (MQTTConnection) async throws -> Value
    ) async throws -> Value {
        let (connection, _) = try await self.connect(
            address: address,
            session: nil,
            identifier: identifier,
            configuration: configuration,
            eventLoop: eventLoop,
            logger: logger
        )
        do {
            let value = try await operation(connection)
            await connection.closeAndCleanup()
            return value
        } catch {
            await connection.closeAndCleanup()
            throw error
        }
    }

    @discardableResult package func closeAndCleanup(sendDisconnect: Bool = true) async -> MQTTSessionStorage {
        self.close(sendDisconnect: sendDisconnect)
        let sessionStorage = self.channelHandler.session
        do {
            try await self.channel.closeFuture.get()
        } catch {
            logger.error("Failed to close connection", metadata: ["error": "\(error)"])
        }
        return sessionStorage
    }

    ///  Wait on connection closing
    public func waitOnClose() async {
        do {
            try await self.channel.closeFuture.get()
        } catch {
            logger.error("Failed to close connection", metadata: ["error": "\(error)"])
        }
    }

    /// Connect to MQTT server and run operations using the connection and then close it.
    ///
    /// `CONNECT` and `DISCONNECT` packets are sent automatically, respectively before and after the `operation` closure is executed.
    /// `DISCONNECT` is sent even if `operation` throws an error.
    /// If you establish a MQTT v5.0 connection (see <doc:mqttnio-v5>), you can define ``MQTTProperties``
    /// to be sent with the `CONNECT` and `DISCONNECT` packets in the ``MQTTConnectionConfiguration/versionConfiguration``.
    ///
    /// - Parameters:
    ///   - address: Internet address of the MQTT server.
    ///   - configuration: Configuration of the MQTT connection.
    ///   - session: The ``MQTTSession`` to use for the connection.
    ///   - eventLoop: EventLoop to run the connection on.
    ///   - logger: Logger to use for the connection. Defaults to the current task-local logger.
    ///   - operation: Closure handling the MQTT connection.
    ///     The closure receives the ``MQTTConnection`` and a `Bool` indicating if there was a previous session present.
    /// - Returns: Value returned from the operation closure.
    public static func withConnection<Value>(
        address: MQTTServerAddress,
        configuration: MQTTConnectionConfiguration = .init(),
        session: MQTTSession,
        eventLoop: any EventLoop = MultiThreadedEventLoopGroup.singleton.any(),
        logger: Logger = Logger.current,
        operation: (MQTTConnection, Bool) async throws -> Value
    ) async throws -> Value {
        do {
            return try await session.storage.mutatingBorrow { sessionStorage in
                let connection: MQTTConnection
                let sessionPresent: Bool
                do {
                    (connection, sessionPresent) = try await self.connect(
                        address: address,
                        session: sessionStorage,
                        identifier: sessionStorage.clientID,
                        configuration: configuration,
                        eventLoop: eventLoop,
                        logger: logger
                    )
                } catch {
                    return (sessionStorage, .failure(error))
                }
                if !sessionPresent { await connection.closeSubscriptions() }

                // stick this in an unstructured task to avoid cancellation on iterating the subscribe
                // request queue. TODO: use `withTaskCancellationShield` when Swift 6.4 comes out
                let task = Task { await connection.handleSessionSubscriptionTasks(session: session) }
                do {
                    let value = try await operation(connection, sessionPresent)
                    session.subscriptionsQueueContinuation.yield(.cancel)
                    await task.value
                    let sessionStorage = await connection.closeAndCleanup()
                    return (sessionStorage, .success(value))
                } catch {
                    session.subscriptionsQueueContinuation.yield(.cancel)
                    await task.value
                    let sessionStorage = await connection.closeAndCleanup()
                    return (sessionStorage, .failure(error))
                }
            }
        } catch UniqueReferenceError.alreadyBorrowed {
            throw MQTTError.alreadyConnectedWithSession
        }
    }

    func closeSubscriptions() {
        self.channelHandler.session.subscriptions.close(error: MQTTError.noSessionPresent)
    }

    /// Publish message to topic.
    ///
    /// - Parameters:
    ///     - topicName: Topic name on which the message is published.
    ///     - payload: Message payload.
    ///     - qos: Quality of Service for message.
    ///     - retain: Whether this is a retained message.
    @inlinable
    public func publish(
        to topicName: String,
        payload: ByteBuffer,
        qos: MQTTQoS,
        retain: Bool = false,
    ) async throws {
        _ = try await _publish(to: topicName, payload: payload, qos: qos, retain: retain, properties: .init())
    }

    /// Ping the server to test if it is still alive and to tell it you are alive.
    ///
    /// You shouldn't need to call this as the ``MQTTConnection`` automatically sends `PINGREQ` messages to the server to ensure the connection is still live.
    /// If you initialize the client with the ``MQTTConnectionConfiguration/pingConfiguration`` to ``MQTTConnectionConfiguration/PingConfiguration/disable``
    /// then these are disabled and it is up to you to send the `PINGREQ` messages yourself.
    public func ping() async throws {
        _ = try await self.sendPacket(MQTTPingreqPacket()) { message in
            guard message.type == .PINGRESP else { return false }
            return true
        }
    }

    /// Wait until there are no active subscriptions opened via this connection or via a ``MQTTSession`` associated with this connection.
    ///
    /// This function waits only for subscriptions that have been acknowledged by the server.
    ///
    /// If new subscriptions are opened while waiting, this function will also wait for those subscriptions to complete.
    ///
    /// - Throws: If connection is closed while waiting it will throw the error that caused the connection to close
    public func waitUntilNoActiveSubscriptions() async throws {
        if self.channelHandler.session.subscriptions.subscriptionIDMap.isEmpty {
            self.logger.trace("No active subscriptions to wait for")
            return
        }
        if self.channelHandler.stateMachine.isClosed() {
            throw MQTTError.connectionClosed
        }
        let id = Self.requestIDGenerator.next()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.logger.trace("Waiting for \(self.channelHandler.session.subscriptions.subscriptionIDMap.count) active subscriptions to complete")
                self.channelHandler.session.subscriptions.addWaitForEmptySubscriptions(id: id, continuation: continuation)
            }
        } onCancel: {
            self.cancelWaitForEmptySubscriptions(id: id)
        }
        self.logger.trace("All active subscriptions completed")
    }

    @usableFromInline
    nonisolated func cancelWaitForEmptySubscriptions(id: Int) {
        self.channel.eventLoop.execute {
            self.assumeIsolated { this in
                this.channelHandler.session.subscriptions.cancelWaitForEmptySubscriptions(id: id)
            }
        }
    }

    #if DistributedTracing
    @usableFromInline
    static func createCommonPublishSpanAttributes(
        address: MQTTServerAddress?,
        configuration: MQTTConnectionConfiguration,
        channel: any Channel
    ) -> SpanAttributes {
        var commonAttributes: SpanAttributes = [
            configuration.tracing.attributeNames.messagingSystemName: .string(configuration.tracing.attributeValues.messagingSystem),
            configuration.tracing.attributeNames.messagingOperationName: "publish",
        ]
        if let remoteAddress = channel.remoteAddress {
            commonAttributes[configuration.tracing.attributeNames.networkPeerAddress] = remoteAddress.ipAddress
            commonAttributes[configuration.tracing.attributeNames.networkPeerPort] = remoteAddress.port
        }
        switch address?.value {
        case let .hostname(host, port):
            commonAttributes[configuration.tracing.attributeNames.serverAddress] = host
            commonAttributes[configuration.tracing.attributeNames.serverPort] = (port == 1883 ? nil : port)
        case let .unixDomainSocket(path):
            commonAttributes[configuration.tracing.attributeNames.serverAddress] = path
        case nil:
            break
        }
        return commonAttributes
    }

    @usableFromInline
    nonisolated func applyCommonPublishAttributes(to attributes: inout SpanAttributes) {
        attributes.merge(self.commonPublishSpanAttributes)
    }

    @usableFromInline
    static func createCommonSubscribeSpanAttributes(
        address: MQTTServerAddress?,
        configuration: MQTTConnectionConfiguration,
        channel: any Channel
    ) -> SpanAttributes {
        var commonAttributes: SpanAttributes = [
            configuration.tracing.attributeNames.messagingSystemName: .string(configuration.tracing.attributeValues.messagingSystem),
            configuration.tracing.attributeNames.messagingOperationName: "subscribe",
        ]
        if let remoteAddress = channel.remoteAddress {
            commonAttributes[configuration.tracing.attributeNames.networkPeerAddress] = remoteAddress.ipAddress
            commonAttributes[configuration.tracing.attributeNames.networkPeerPort] = remoteAddress.port
        }
        switch address?.value {
        case let .hostname(host, port):
            commonAttributes[configuration.tracing.attributeNames.serverAddress] = host
            commonAttributes[configuration.tracing.attributeNames.serverPort] = (port == 1883 ? nil : port)
        case let .unixDomainSocket(path):
            commonAttributes[configuration.tracing.attributeNames.serverAddress] = path
        case nil:
            break
        }
        return commonAttributes
    }

    @usableFromInline
    nonisolated func applyCommonSubscribeAttributes(to attributes: inout SpanAttributes) {
        attributes.merge(self.commonSubscribeSpanAttributes)
    }
    #endif
    /// Connect to MQTT server and return the connection and whether there was a previous session present.
    ///
    /// - Parameters:
    ///   - address: Internet address of the MQTT server.
    ///   - session: Optional ``MQTTSession`` to use for the connection.
    ///   - identifier: Client identifier for the server. Used if no session is provided.
    ///   - configuration: Configuration of the MQTT connection.
    ///   - eventLoop: `EventLoop` to run the connection on.
    ///   - logger: `Logger` to use for the connection.
    ///
    /// - Returns: Tuple of the ``MQTTConnection`` and a `Bool` indicating if there was a previous session present.
    private static func connect(
        address: MQTTServerAddress,
        session: MQTTSessionStorage?,
        identifier: String,
        configuration: MQTTConnectionConfiguration,
        eventLoop: any EventLoop = MultiThreadedEventLoopGroup.singleton.any(),
        logger: Logger
    ) async throws -> (MQTTConnection, Bool) {
        let _session = session ?? MQTTSessionStorage(clientID: identifier, logger: logger)
        let connection: MQTTConnection
        switch configuration.transport.base {
        case .tcp(let tlsConfiguration), .webSocket(_, let tlsConfiguration):
            let future =
                if eventLoop.inEventLoop {
                    self._makeConnection(
                        address: address,
                        configuration: configuration,
                        tlsConfiguration: tlsConfiguration.base,
                        session: _session,
                        eventLoop: eventLoop,
                        logger: logger
                    )
                } else {
                    eventLoop.flatSubmit {
                        self._makeConnection(
                            address: address,
                            configuration: configuration,
                            tlsConfiguration: tlsConfiguration.base,
                            session: _session,
                            eventLoop: eventLoop,
                            logger: logger
                        )
                    }
                }
            connection = try await future.get()
        #if QUIC
        case .quic(let quicConfiguration, let serverName):
            guard #available(iOS 26, macOS 26, tvOS 26, watchOS 26, visionOS 26, *) else {
                // TODO: handle gracefully
                preconditionFailure("QUIC is available only on Apple OS 26+")
            }
            connection = try await _makeQUICConnection(
                address: address,
                configuration: configuration,
                quicConfiguration: quicConfiguration,
                serverName: serverName,
                session: _session,
                eventLoop: eventLoop,
                logger: logger
            )
        #endif
        }
        try await connection.waitOnInitialized()

        // cleanSession means different things for v3.1.1 and v5.0. If you set cleanSession in v3.1.1 it will
        // also not save the session, but you can set cleanSession (called cleanStart in v5) in v5 as it
        // will save the session if the session expiry interval is set. Therefore we can start with clean start
        // if our session is empty on v5
        let cleanSession =
            if let session {
                switch configuration.version {
                case .v3_1_1:
                    false
                case .v5_0:
                    session.subscriptions.subscriptionIDMap.isEmpty && session.inflight.packets.isEmpty
                }
            } else {
                true
            }
        do {
            let sessionPresent = try await connection.sendConnect(clientID: _session.clientID, cleanSession: cleanSession)
            return (connection, sessionPresent)
        } catch {
            // if connect fails then close the connection
            await connection.closeAndCleanup(sendDisconnect: false)
            throw error
        }
    }

    func waitOnInitialized() async throws {
        try await self.channelHandler.waitOnInitialized().get()
    }

    /// Send CONNECT packet
    ///
    /// - Parameters:
    ///   - clientID: Client identifier to use for the connection.
    ///   - cleanSession: Whether to start a clean session.
    ///
    /// - Returns: Whether there was a previous session present.
    package func sendConnect(clientID: String, cleanSession: Bool) async throws -> Bool {
        let publish =
            switch configuration.versionConfiguration {
            case .v3_1_1(let will):
                will.map {
                    MQTTPublishInfo(
                        qos: $0.qos,
                        retain: $0.retain,
                        dup: false,
                        topicName: $0.topicName,
                        payload: $0.payload,
                        properties: .init()
                    )
                }
            case .v5_0(_, _, let will, _):
                will.map {
                    MQTTPublishInfo(
                        qos: $0.qos,
                        retain: $0.retain,
                        dup: false,
                        topicName: $0.topicName,
                        payload: $0.payload,
                        properties: $0.properties
                    )
                }
            }
        let authenticator: (any MQTTAuthenticator)?
        var properties: MQTTProperties
        (authenticator, properties) =
            switch configuration.versionConfiguration {
            case .v3_1_1:
                (nil, .init())
            case .v5_0(let connectProperties, _, _, let authenticator):
                (authenticator, connectProperties)
            }

        if let authenticator {
            properties.addOrReplace(.authenticationMethod(authenticator.methodName))
        }
        let packet = MQTTConnectPacket(
            cleanSession: cleanSession,
            keepAliveSeconds: UInt16(configuration.keepAliveInterval.components.seconds),
            clientIdentifier: clientID,
            userName: configuration.userName,
            password: configuration.password,
            properties: properties,
            will: publish
        )
        return try await self._connect(packet: packet, authWorkflow: authenticator).sessionPresent
    }

    /// Iterates over subscription tasks in the session queue and handles them.
    func handleSessionSubscriptionTasks(session: MQTTSession) async {
        for await task in session.subscriptionsQueue {
            switch task {
            case .subscribe(let queuedSubscription):
                let packet = MQTTSubscribePacket(
                    subscriptions: queuedSubscription.subscriptions,
                    properties: queuedSubscription.properties,
                    packetId: self.updatePacketId()
                )
                let promise = self.channel.eventLoop.makePromise(of: SubscriptionInfo.self)
                self.channelHandler.subscribe(
                    id: queuedSubscription.id,
                    streamContinuation: queuedSubscription.continuation,
                    packet: packet,
                    promise: .nio(promise),
                    requestID: Self.requestIDGenerator.next()
                )
                do {
                    let subscriptionInfo = try await promise.futureResult.get()
                    queuedSubscription.subscribeContinuation.yield(.init(subAckPacket: subscriptionInfo.subAckPacket))
                    queuedSubscription.subscribeContinuation.finish()
                } catch {
                    queuedSubscription.subscribeContinuation.finish(throwing: error)
                    queuedSubscription.continuation.finish()
                }
            case .unsubscribe(let queuedUnsubscription):
                do {
                    try await self.unsubscribe(id: queuedUnsubscription.id, properties: queuedUnsubscription.properties)
                } catch {
                    self.logger.info("Error unsubscribing from channel", metadata: ["mqtt_subscription": .stringConvertible(queuedUnsubscription.id)])
                }
            case .cancel:
                return
            }
        }
    }

    func sendDisconnect() throws {
        if channel.isActive {
            let disconnectPacket: MQTTDisconnectPacket =
                switch self.configuration.versionConfiguration {
                case .v3_1_1:
                    MQTTDisconnectPacket()
                case .v5_0(_, let disconnectProperties, _, _):
                    MQTTDisconnectPacket(properties: disconnectProperties)
                }
            try self.sendPacketNoWait(disconnectPacket)
        }
    }

    /// Close connection
    public nonisolated func close() {
        self.close(sendDisconnect: true)
    }

    /// Close connection
    nonisolated func close(sendDisconnect: Bool = true) {
        guard self.isClosed.compareExchange(expected: false, desired: true, successOrdering: .relaxed, failureOrdering: .relaxed).exchanged
        else {
            return
        }
        self.channel.eventLoop.execute {
            self.assumeIsolated {
                if sendDisconnect {
                    try? $0.sendDisconnect()
                }
                $0.channel.close(mode: .output, promise: nil)
            }
        }
    }

    private static func _makeConnection(
        address: MQTTServerAddress,
        configuration: MQTTConnectionConfiguration,
        tlsConfiguration: MQTTConnectionConfiguration.Transport.TLS.Base,
        session: MQTTSessionStorage,
        eventLoop: any EventLoop,
        logger: Logger
    ) -> EventLoopFuture<MQTTConnection> {
        eventLoop.assertInEventLoop()

        let host =
            switch address.value {
            case .hostname(let hostname, _):
                hostname
            case .unixDomainSocket(let path):
                path
            }

        let channelPromise = eventLoop.makePromise(of: (any Channel).self)
        do {
            let connect = try Self._getBootstrap(tlsConfiguration: tlsConfiguration, eventLoopGroup: eventLoop, host: host, logger: logger)
                .connectTimeout(.init(configuration.connectTimeout))
                .channelInitializer { channel in
                    do {
                        // are we using websockets
                        if case .webSocket(let webSocketConfiguration, _) = configuration.transport.base {
                            // prepare for websockets and on upgrade add handlers
                            let promise = eventLoop.makePromise(of: Void.self)
                            promise.futureResult.map { _ in channel }
                                .cascade(to: channelPromise)

                            return Self._setupChannelForWebSockets(
                                channel,
                                address: address,
                                tlsConfiguration: tlsConfiguration,
                                webSocketConfiguration: webSocketConfiguration,
                                upgradePromise: promise
                            ) {
                                try self._setupChannel(channel, configuration: configuration, session: session, logger: logger)
                            }
                        } else {
                            try self._setupChannel(channel, configuration: configuration, session: session, logger: logger)
                        }
                        return eventLoop.makeSucceededVoidFuture()
                    } catch {
                        channelPromise.fail(error)
                        return eventLoop.makeFailedFuture(error)
                    }
                }

            let future: EventLoopFuture<any Channel>
            switch address.value {
            case .hostname(let host, let port):
                future = connect.connect(host: host, port: port)
                future.whenSuccess { _ in
                    logger.debug("Client connected to \(host):\(port)")
                }
            case .unixDomainSocket(let path):
                future = connect.connect(unixDomainSocketPath: path)
                future.whenSuccess { _ in
                    logger.debug("Client connected to socket path \(path)")
                }
            }

            future
                .map { channel in
                    if !configuration.useWebSockets {
                        channelPromise.succeed(channel)
                    }
                }
                .cascadeFailure(to: channelPromise)
        } catch {
            channelPromise.fail(error)
        }

        return channelPromise.futureResult.flatMapThrowing { channel in
            let handler = try channel.pipeline.syncOperations.handler(type: MQTTChannelHandler.self)
            return MQTTConnection(
                channel: channel,
                channelHandler: handler,
                configuration: configuration,
                address: address,
                logger: logger
            )
        }
    }

    package static func setupChannelAndConnect(
        _ channel: any Channel,
        configuration: MQTTConnectionConfiguration = .init(),
        session: MQTTSessionStorage,
        logger: Logger = Logger.current
    ) async throws -> MQTTConnection {
        if !channel.eventLoop.inEventLoop {
            return try await channel.eventLoop.flatSubmit {
                self._setupChannelAndConnect(
                    channel,
                    configuration: configuration,
                    session: session,
                    logger: logger
                )
            }.get()
        }
        return try await self._setupChannelAndConnect(
            channel,
            configuration: configuration,
            session: session,
            logger: logger
        ).get()
    }

    private static func _setupChannelAndConnect(
        _ channel: any Channel,
        configuration: MQTTConnectionConfiguration,
        session: MQTTSessionStorage,
        logger: Logger
    ) -> EventLoopFuture<MQTTConnection> {
        do {
            return channel.connect(to: try SocketAddress(ipAddress: "127.0.0.1", port: 1883)).flatMap {
                channel.eventLoop.makeCompletedFuture {
                    let handler = try self._setupChannel(
                        channel,
                        configuration: configuration,
                        session: session,
                        logger: logger
                    )
                    return MQTTConnection(
                        channel: channel,
                        channelHandler: handler,
                        configuration: configuration,
                        address: .hostname("127.0.0.1", port: 1883),
                        logger: logger
                    )
                }
            }
        } catch {
            return channel.eventLoop.makeFailedFuture(error)
        }
    }

    @discardableResult
    static func _setupChannel(
        _ channel: any Channel,
        configuration: MQTTConnectionConfiguration,
        session: MQTTSessionStorage,
        logger: Logger
    ) throws -> MQTTChannelHandler {
        channel.eventLoop.assertInEventLoop()
        let mqttChannelHandler = MQTTChannelHandler(
            configuration: MQTTChannelHandler.Configuration(configuration),
            eventLoop: channel.eventLoop,
            session: session,
            logger: logger
        )
        try channel.pipeline.syncOperations.addHandler(mqttChannelHandler)
        return mqttChannelHandler
    }

    private static func _getBootstrap(
        tlsConfiguration: MQTTConnectionConfiguration.Transport.TLS.Base,
        eventLoopGroup: any EventLoopGroup,
        host: String,
        logger: Logger
    ) throws -> NIOClientTCPBootstrap {
        var serverName: String {
            if case .enable(_, let sniServerName) = tlsConfiguration, let sniServerName {
                sniServerName
            } else {
                host
            }
        }

        let bootstrap: NIOClientTCPBootstrap
        #if canImport(Network)
        // if eventLoop is compatible with NIOTransportServices create a NIOTSConnectionBootstrap
        if let tsBootstrap = NIOTSConnectionBootstrap(validatingGroup: eventLoopGroup) {
            // create NIOClientTCPBootstrap with NIOTS TLS provider
            let options: NWProtocolTLS.Options
            if case .enable(let tlsConfigType, _) = tlsConfiguration {
                switch tlsConfigType {
                case .ts(let tsConfig):
                    options = try tsConfig.getNWProtocolTLSOptions(logger: logger)
                #if os(macOS) || os(Linux) || os(Android) || os(Android)
                case .niossl:
                    throw MQTTError.wrongTLSConfig
                #endif
                }
            } else {
                options = NWProtocolTLS.Options()
            }
            sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, serverName)
            let tlsProvider = NIOTSClientTLSProvider(tlsOptions: options)
            bootstrap = NIOClientTCPBootstrap(tsBootstrap, tls: tlsProvider)
            if case .enable = tlsConfiguration {
                return bootstrap.enableTLS()
            }
            return bootstrap
        }
        #endif

        #if os(macOS) || os(Linux) || os(Android)
        if let clientBootstrap = ClientBootstrap(validatingGroup: eventLoopGroup) {
            if case .enable(let tlsConfig, _) = tlsConfiguration {
                let tlsConfiguration: TLSConfiguration
                switch tlsConfig {
                case .niossl(let config):
                    tlsConfiguration = config
                #if os(macOS)
                case .ts:
                    throw MQTTError.wrongTLSConfig
                #endif
                }
                let sslContext = try NIOSSLContext(configuration: tlsConfiguration)
                let tlsProvider = try NIOSSLClientTLSProvider<ClientBootstrap>(context: sslContext, serverHostname: serverName)
                bootstrap = NIOClientTCPBootstrap(clientBootstrap, tls: tlsProvider)
                return bootstrap.enableTLS()
            } else {
                bootstrap = NIOClientTCPBootstrap(clientBootstrap, tls: NIOInsecureNoTLS())
            }
            return bootstrap
        }
        #endif
        preconditionFailure("Cannot create bootstrap for the supplied EventLoop")
    }

    private static func _setupChannelForWebSockets(
        _ channel: any Channel,
        address: MQTTServerAddress,
        tlsConfiguration: MQTTConnectionConfiguration.Transport.TLS.Base,
        webSocketConfiguration: MQTTConnectionConfiguration.Transport.WebSocketConfiguration,
        upgradePromise promise: EventLoopPromise<Void>,
        afterHandlerAdded: @Sendable @escaping () throws -> Void
    ) -> EventLoopFuture<Void> {
        var hostHeader: String {
            if case .enable(_, let sniServerName) = tlsConfiguration, let sniServerName {
                return sniServerName
            }
            switch (tlsConfiguration, address.value) {
            case (.enable, .hostname(let host, let port)) where port != 443:
                return "\(host):\(port)"
            case (.disable, .hostname(let host, let port)) where port != 80:
                return "\(host):\(port)"
            case (.enable, .hostname(let host, _)), (.disable, .hostname(let host, _)):
                return host
            case (.enable, .unixDomainSocket(let path)), (.disable, .unixDomainSocket(let path)):
                return path
            }
        }

        // initial HTTP request handler, before upgrade
        let httpHandler = WebSocketInitialRequestHandler(
            host: hostHeader,
            urlPath: webSocketConfiguration.urlPath,
            additionalHeaders: .init(webSocketConfiguration.initialRequestHeaders),
            upgradePromise: promise
        )

        // create random key for request key
        let requestKey = (0..<16).map { _ in UInt8.random(in: .min ..< .max) }
        let websocketUpgrader = NIOWebSocketClientUpgrader(
            requestKey: Data(requestKey).base64EncodedString(),
            maxFrameSize: webSocketConfiguration.maxFrameSize
        ) { channel, _ in
            let future = channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(WebSocketHandler())
                try afterHandlerAdded()
            }
            future.cascade(to: promise)
            return future
        }
        let upgradeConfig: NIOHTTPClientUpgradeSendableConfiguration = (
            upgraders: [websocketUpgrader],
            completionHandler: { _ in
                channel.pipeline.removeHandler(httpHandler, promise: nil)
            }
        )

        // add HTTP handler with web socket upgrade
        return channel.pipeline.addHTTPClientHandlers(withClientUpgrade: upgradeConfig).flatMap {
            channel.pipeline.addHandler(httpHandler)
        }
    }

    /// connect to broker
    func _connect(
        packet: MQTTConnectPacket,
        authWorkflow: (any MQTTAuthenticator)?
    ) async throws -> MQTTConnAckPacket {
        let message = try await self.sendPacket(packet) { message -> Bool in
            guard message.type == .CONNACK || message.type == .AUTH else { throw MQTTError.failedToConnect }
            return true
        }

        // process connack or auth messages
        switch message {
        case let connack as MQTTConnAckPacket:
            if connack.sessionPresent {
                try await self.resendOnRestart()
            } else {
                self.channelHandler.session.inflight.clear()
            }
            let ack = try self.processConnack(connack)
            return ack
        case let auth as MQTTAuthPacket:
            // auth messages require an auth workflow closure
            guard let authWorkflow else { throw MQTTError.authWorkflowRequired }
            let result = try await self.processAuth(auth, authWorkflow: authWorkflow)
            // once auth workflow is finished we should receive a connack
            guard let connAckPacket = result as? MQTTConnAckPacket else { throw MQTTError.unexpectedPacket }
            return connAckPacket
        default:
            throw MQTTError.unexpectedPacket
        }
    }

    func sendPacketNoWait(_ packet: any MQTTPacket) throws {
        try self.channelHandler.sendPacketNoWait(packet)
    }

    func sendPacket(
        _ message: any MQTTPacket,
        checkInbound: @escaping (any MQTTPacket) throws -> Bool
    ) async throws -> any MQTTPacket {
        let requestID = Self.requestIDGenerator.next()
        return try await withTaskCancellationHandler {
            if Task.isCancelled {
                throw MQTTError.cancelled
            }
            return try await withCheckedThrowingContinuation { continuation in
                self.channelHandler.sendPacket(message, promise: .swift(continuation), requestID: requestID, checkInbound: checkInbound)
            }
        } onCancel: {
            self.cancel(requestID: requestID)
        }
    }

    @usableFromInline
    nonisolated func cancel(requestID: Int) {
        self.channel.eventLoop.execute {
            self.assumeIsolated { this in
                this.channelHandler.cancel(requestID: requestID)
            }
        }
    }

    /// Resend PUBLISH and PUBREL messages
    func resendOnRestart() async throws {
        let inflight = self.channelHandler.session.inflight.packets
        self.channelHandler.session.inflight.clear()
        for packet in inflight {
            switch packet {
            case let publish as MQTTPublishPacket:
                let newPacket = MQTTPublishPacket(
                    publish: .init(
                        qos: publish.publish.qos,
                        retain: publish.publish.retain,
                        dup: true,
                        topicName: publish.publish.topicName,
                        payload: publish.publish.payload,
                        properties: publish.publish.properties
                    ),
                    packetId: publish.packetId
                )
                _ = try await self.publish(packet: newPacket)
            case let pubRel as MQTTPubAckPacket:
                _ = try await self.pubRel(packet: pubRel)
            default:
                break
            }
        }
    }

    func processConnack(_ connack: MQTTConnAckPacket) throws -> MQTTConnAckPacket {
        // connack doesn't return a packet id so this is always 32767. Need a better way to choose first packet id
        self.globalPacketId.store(connack.packetId + 32767, ordering: .relaxed)
        switch self.configuration.version {
        case .v3_1_1:
            if connack.returnCode != 0 {
                let returnCode = MQTTError.ConnectionReturnValue(rawValue: connack.returnCode) ?? .unrecognizedReturnValue
                throw MQTTError.connectionError(returnCode)
            }
        case .v5_0:
            if connack.returnCode > 0x7F {
                let returnCode = MQTTReasonCode(rawValue: connack.returnCode) ?? .unrecognisedReason
                throw MQTTError.reasonError(.init(reason: returnCode, properties: connack.properties))
            }
        }

        for property in connack.properties.properties {
            // alter pingreq interval based on session expiry returned from server
            if case .serverKeepAlive(let keepAliveInterval) = property {
                let pingTimeout = TimeAmount.seconds(max(Int64(keepAliveInterval - 5), 5))
                self.channelHandler.updatePingreqTimeout(pingTimeout)
            }
            // client identifier
            if case .assignedClientIdentifier(let identifier) = property {
                self.channelHandler.session.clientID = identifier
            }
            // max QoS
            if case .maximumQoS(let qos) = property {
                self.connectionParameters.maxQoS = qos
            }
            // max packet size
            if case .maximumPacketSize(let maxPacketSize) = property {
                self.channelHandler.maxPacketSize = maxPacketSize
            }
            // supports retain
            if case .retainAvailable(let retainValue) = property, let retainAvailable = (retainValue != 0 ? true : false) {
                self.connectionParameters.retainAvailable = retainAvailable
            }
            // max topic alias
            if case .topicAliasMaximum(let max) = property {
                self.connectionParameters.maxTopicAlias = max
            }
            // supports subscription identifiers
            if case .subscriptionIdentifierAvailable(let value) = property {
                self.channelHandler.subscriptionIdentifiersAvailable = value != 0
            }
        }
        return connack
    }

    func processAuth(
        _ packet: MQTTAuthPacket,
        authWorkflow: any MQTTAuthenticator
    ) async throws -> any MQTTPacket {
        let auth = MQTTAuthV5(reason: packet.reason, properties: packet.properties)
        // Authenticate
        var authResponse = try await authWorkflow.authenticate(auth)
        // Add authentication name to response
        authResponse.properties.append(.authenticationMethod(authWorkflow.methodName))
        let responsePacket = MQTTAuthPacket(reason: authResponse.reason, properties: authResponse.properties)
        // Send response
        let result = try await self.sendPacket(responsePacket) { message -> Bool in
            guard message.type == .CONNACK || message.type == .AUTH else { throw MQTTError.failedToConnect }
            return true
        }
        switch result {
        case let connack as MQTTConnAckPacket:
            return connack
        case let auth as MQTTAuthPacket:
            switch auth.reason {
            case .continueAuthentication:
                return try await processAuth(auth, authWorkflow: authWorkflow)
            case .success:
                return auth
            default:
                throw MQTTError.badResponse
            }
        default:
            throw MQTTError.unexpectedPacket
        }
    }

    /// Publish message to topic
    @usableFromInline
    func _publish(
        to topicName: String,
        payload: ByteBuffer,
        qos: MQTTQoS,
        retain: Bool = false,
        properties: MQTTProperties
    ) async throws -> MQTTAckV5? {
        #if DistributedTracing
        var info = MQTTPublishInfo(qos: qos, retain: retain, dup: false, topicName: topicName, payload: payload, properties: properties)
        if self.configuration.version == .v5_0, let tracer = self.tracer {
            return try await tracer.withSpan("publish \(topicName)", ofKind: .producer) { span in
                if !(span is NoOpTracer.Span) {
                    tracer.inject(span.context, into: &info, using: self.configuration.tracing.contextPropagator.injector)
                    span.updateAttributes { attributes in
                        self.applyCommonPublishAttributes(to: &attributes)
                        attributes[self.configuration.tracing.attributeNames.messagingDestinationName] = topicName
                    }
                }
                let packetId = self.updatePacketId()
                let packet = MQTTPublishPacket(publish: info, packetId: packetId)
                return try await self.publish(packet: packet)
            }
        } else {
            let packetId = self.updatePacketId()
            let packet = MQTTPublishPacket(publish: info, packetId: packetId)
            return try await self.publish(packet: packet)
        }
        #else
        let info = MQTTPublishInfo(qos: qos, retain: retain, dup: false, topicName: topicName, payload: payload, properties: properties)
        let packetId = self.updatePacketId()
        let packet = MQTTPublishPacket(publish: info, packetId: packetId)
        return try await self.publish(packet: packet)
        #endif
    }

    /// Publish message to topic
    /// - Parameters:
    ///     - packet: Publish packet
    func publish(packet: MQTTPublishPacket) async throws -> MQTTAckV5? {
        // check publish validity
        // check qos against server max qos
        guard self.connectionParameters.maxQoS.rawValue >= packet.publish.qos.rawValue else {
            throw MQTTPacketError.qosInvalid
        }
        // check if retain is available
        guard packet.publish.retain == false || self.connectionParameters.retainAvailable else {
            throw MQTTPacketError.retainUnavailable
        }
        for p in packet.publish.properties {
            // check topic alias
            if case .topicAlias(let alias) = p {
                guard alias <= self.connectionParameters.maxTopicAlias, alias != 0 else {
                    throw MQTTPacketError.topicAliasOutOfRange
                }
            }
            if case .subscriptionIdentifier = p {
                throw MQTTPacketError.publishIncludesSubscription
            }
        }
        // check topic name
        guard !packet.publish.topicName.contains(where: { $0 == "#" || $0 == "+" }) else {
            throw MQTTPacketError.invalidTopicName
        }

        if packet.publish.qos == .atMostOnce {
            // don't send a packet id if QOS is at most once. (MQTT-2.3.1-5)
            try self.sendPacketNoWait(packet)
            return nil
        }

        self.channelHandler.session.inflight.add(packet: packet)
        let ackPacket: any MQTTPacket
        do {
            ackPacket = try await self.sendPacket(packet) { message in
                guard message.packetId == packet.packetId else { return false }
                self.channelHandler.session.inflight.remove(id: packet.packetId)
                if packet.publish.qos == .atLeastOnce {
                    guard message.type == .PUBACK else {
                        throw MQTTError.unexpectedPacket
                    }
                } else if packet.publish.qos == .exactlyOnce {
                    guard message.type == .PUBREC else {
                        throw MQTTError.unexpectedPacket
                    }
                }
                if let pubAckPacket = message as? MQTTPubAckPacket {
                    if pubAckPacket.reason.rawValue > 0x7F {
                        throw MQTTError.reasonError(.init(reason: pubAckPacket.reason, properties: pubAckPacket.properties))
                    }
                }
                return true
            }
        } catch {
            // if publish caused server to close the connection then remove from inflight array
            if case MQTTError.serverDisconnection(let ack) = error,
                ack.reason == .malformedPacket
            {
                self.channelHandler.session.inflight.remove(id: packet.packetId)
            }
            throw error
        }
        let ackInfo = (ackPacket as? MQTTPubAckPacket).map { MQTTAckV5(reason: $0.reason, properties: $0.properties) }
        if packet.publish.qos == .exactlyOnce {
            let pubRelPacket = MQTTPubAckPacket(type: .PUBREL, packetId: packet.packetId)
            _ = try await self.pubRel(packet: pubRelPacket)
            return ackInfo
        }
        return ackInfo
    }

    func pubRel(packet: MQTTPubAckPacket) async throws -> any MQTTPacket {
        self.channelHandler.session.inflight.add(packet: packet)
        return try await self.sendPacket(packet) { message in
            guard message.packetId == packet.packetId else { return false }
            guard message.type != .PUBREC else { return false }
            self.channelHandler.session.inflight.remove(id: packet.packetId)
            guard message.type == .PUBCOMP else {
                throw MQTTError.unexpectedPacket
            }
            if let pubAckPacket = message as? MQTTPubAckPacket {
                if pubAckPacket.reason.rawValue > 0x7F {
                    throw MQTTError.reasonError(.init(reason: pubAckPacket.reason, properties: pubAckPacket.properties))
                }
            }
            return true
        }
    }

    func updatePacketId() -> UInt16 {
        let id = self.globalPacketId.wrappingAdd(1, ordering: .relaxed).newValue
        // packet id must be non-zero
        return id == 0 ? self.globalPacketId.wrappingAdd(1, ordering: .relaxed).newValue : id
    }
}

extension MQTTConnection {
    /// Connection parameters. Limits set by either client or server.
    struct ConnectionParameters {
        var maxQoS: MQTTQoS = .exactlyOnce
        var retainAvailable: Bool = true
        var maxTopicAlias: UInt16 = 65535
    }
}
