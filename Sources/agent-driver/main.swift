import AgentDriverCore
import AgentDriverDarwin
import Darwin
import Foundation

PlatformDriverRegistry.shared.register(platform: "darwin") { DarwinDriver() }

let args = CommandLine.arguments

if args.count >= 2 && args[1] == "--daemon-server" {
    signal(SIGPIPE, SIG_IGN)
    do {
        let driver = try PlatformDriverRegistry.shared.resolveCurrent()
        let server = DaemonServer(driver: driver)
        try server.run(idleTimeoutSec: BuildInfo.defaultIdleTimeoutSec)
        exit(ExitCode.ok.rawValue)
    } catch let derr as DriverError {
        fputs(JsonCodec.serialize(derr.toCliEnvelope()) + "\n", stderr)
        exit(derr.errorClass.exitCode.rawValue)
    } catch {
        fputs("{\"ok\":false,\"error_class\":\"driver_unavailable\",\"message\":\"\(error.localizedDescription)\"}\n", stderr)
        exit(ExitCode.error.rawValue)
    }
} else {
    do {
        let driver = try PlatformDriverRegistry.shared.resolveCurrent()
        let cli = CliClient(args: args, driver: driver)
        exit(cli.run())
    } catch let derr as DriverError {
        print(JsonCodec.serialize(derr.toCliEnvelope()))
        exit(derr.errorClass.exitCode.rawValue)
    } catch {
        print("{\"ok\":false,\"error_class\":\"driver_unavailable\",\"message\":\"\(error.localizedDescription)\"}")
        exit(ExitCode.error.rawValue)
    }
}
