@_exported import BlockerCore
import BlockerStorage

// The app imports only `BlockerKit`. These aliases expose the BlockerStorage value types the app
// needs, without exposing the storage internals (SharedContainer, ListCompiler, …). BlockerKit
// does not depend on BlockerPlatform: the app never links the tunnel core.
public typealias FilterConfiguration = BlockerStorage.FilterConfiguration
public typealias ListConfiguration = BlockerStorage.ListConfiguration
public typealias QueryEvent = BlockerStorage.QueryEvent
public typealias QueryAction = BlockerStorage.QueryAction
public typealias TunnelStatus = BlockerStorage.TunnelStatus
public typealias DeadlineResponse = BlockerStorage.DeadlineResponse
public typealias ConfigurationError = BlockerStorage.ConfigurationError
public typealias ReservedListIDError = BlockerStorage.ReservedListIDError
public typealias ListDownloadError = BlockerStorage.ListDownloadError
