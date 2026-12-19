// Generate throwaway inputs for the compiler only. No app or preview is executed.
// Xcode injects these four literal functions into AppKit previews after scanning
// the original sources. Exercising the same inference catches broken previews.
import Foundation
import SwiftParser
import SwiftSyntax

final class Literals: SyntaxVisitor {
    var sites: [(Range<Int>,String)] = []
    func save(_ node: some SyntaxProtocol, _ kind: String) -> SyntaxVisitorContinueKind {
        let range = node.positionAfterSkippingLeadingTrivia.utf8Offset..<node.endPositionBeforeTrailingTrivia.utf8Offset
        sites.append((range,kind))
        return .skipChildren
    }
    override func visit(_ node: MacroExpansionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: IntegerLiteralExprSyntax) -> SyntaxVisitorContinueKind { save(node,"Integer") }
    override func visit(_ node: FloatLiteralExprSyntax) -> SyntaxVisitorContinueKind { save(node,"Float") }
    override func visit(_ node: BooleanLiteralExprSyntax) -> SyntaxVisitorContinueKind { save(node,"Boolean") }
    override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        guard node.segments.count == 1, node.segments.first?.is(StringSegmentSyntax.self) == true else {return .skipChildren}
        return save(node,"String")
    }
}

let source = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
let scan = Literals(viewMode:.sourceAccurate)
scan.walk(Parser.parse(source:source))
var input = Array(source.utf8)
for (i,site) in scan.sites.enumerated().reversed() {
    let (range,kind) = site
    let value = String(decoding:input[range],as:UTF8.self)
    let call = "__designTime\(kind)(\"#offline_\(i)\", fallback: \(value))"
    input.replaceSubrange(range,with:call.utf8)
}
for kind in ["Float","String","Integer","Boolean"] {
    print("import func SwiftUI.__designTime\(kind)")
}
print(String(decoding:input,as:UTF8.self))
