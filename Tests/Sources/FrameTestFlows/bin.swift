import Foundation
import TestFlows

@main
enum FrameTestCLI {
    static func main() async {
        await TestFlowCLI.run(FrameTestSuite.suite)
    }
}
