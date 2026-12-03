import DNSChangerApp

@main
struct DNSChangerMain {
    @MainActor
    static func main() {
        DNSChangerAppLauncher.run()
    }
}
