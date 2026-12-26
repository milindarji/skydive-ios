#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat Examples/CellUseDemo/GrokDecision.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'

func expect(_ raw: String, _ wanted: GrokDecision) {
    let got = try! GrokDecision.parse(raw)
    precondition(got == wanted, "\(raw) -> \(got)")
}
func rejects(_ raw: String) {
    do {
        _ = try GrokDecision.parse(raw)
        preconditionFailure("accepted \(raw)")
    } catch {}
}

expect(#"{"action":"tap","x":0.25,"y":0.4}"#, .tap(x: 0.25, y: 0.4))
expect("Here is the step:\n{\"action\":\"home\"}", .home)
expect(#"{"action":"scroll_down"}"#, .swipe(fromX: 0.5, fromY: 0.72, toX: 0.5, toY: 0.32))
expect(#"{"action":"type","text":"Hello"}"#, .type("Hello"))
expect(#"{"action":"listen","reply":"Calculator is open."}"#, .listen(reply: "Calculator is open."))
expect(#"{"action":"stop"}"#, .stop)
rejects(#"{"action":"tap","x":1.4,"y":0.4}"#)
rejects(#"{"action":"type","text":"bad\nline"}"#)
rejects(#"{"action":"purchase"}"#)
print("Grok decision checks passed.")
SWIFT
swiftc -swift-version 6 "$tmp/main.swift" -o "$tmp/grok-decision-test"
"$tmp/grok-decision-test"
