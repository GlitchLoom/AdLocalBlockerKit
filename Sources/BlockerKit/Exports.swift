@_exported import BlockerCore
import BlockerPlatform

// The app imports only `BlockerKit`. These aliases expose the BlockerPlatform value types the
// app needs, without exposing the platform internals (SharedContainer, DNSTunnelCore, …).
public typealias FilterConfiguration = BlockerPlatform.FilterConfiguration
public typealias ListConfiguration = BlockerPlatform.ListConfiguration
public typealias QueryEvent = BlockerPlatform.QueryEvent
public typealias QueryAction = BlockerPlatform.QueryAction
public typealias TunnelStatus = BlockerPlatform.TunnelStatus
public typealias ConfigurationError = BlockerPlatform.ConfigurationError
public typealias ListDownloadError = BlockerPlatform.ListDownloadError
