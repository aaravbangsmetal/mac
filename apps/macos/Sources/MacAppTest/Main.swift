import Foundation
import MacKit

@main
struct MacAppTestMain {
    static func main() async {
        let code = await CheckRunner.shared.runAll()
        exit(code)
    }
}
