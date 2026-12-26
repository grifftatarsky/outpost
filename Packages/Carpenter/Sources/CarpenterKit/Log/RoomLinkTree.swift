import Foundation

struct RoomLinkTree {
    private struct Node {
        let parent: Int
        let jump: Int
        let depth: Int
    }

    private static let root = 0

    private let chains: RoomChains
    private var nodes = [Node(parent: root, jump: root, depth: 0)]
    private var nodeOf: [EntryHash: Int] = [:]

    init(_ chains: RoomChains) { self.chains = chains }

    var count: Int { nodes.count }

    func node(of entry: EntryHash) -> Int? { nodeOf[entry] }

    func parent(of node: Int) -> Int { nodes[node].parent }

    mutating func place(_ entry: EntryHash) -> Int? {
        var unplaced: [EntryHash] = []
        var next = chains.author(of: entry) == nil ? nil : entry
        while let hash = next, nodeOf[hash] == nil {
            unplaced.append(hash)
            next = chains.previous(to: hash)
        }
        var parent = next.flatMap { nodeOf[$0] } ?? Self.root
        for hash in unplaced.reversed() {
            let (above, skipped) = (nodes[parent], nodes[nodes[parent].jump])
            let isEven = above.depth - skipped.depth == skipped.depth - nodes[skipped.jump].depth
            nodes.append(Node(parent: parent, jump: isEven ? skipped.jump : parent, depth: above.depth + 1))
            parent = nodes.count - 1
            nodeOf[hash] = parent
        }
        return nodeOf[entry]
    }

    func isOnLine(_ node: Int, through tip: Int) -> Bool {
        climb(from: tip, to: nodes[node].depth) == node
    }

    func junction(of one: Int, and other: Int) -> Int {
        let depth = min(nodes[one].depth, nodes[other].depth)
        var (one, other) = (climb(from: one, to: depth), climb(from: other, to: depth))
        while one != other {
            let jumps = nodes[one].jump != nodes[other].jump
            one = jumps ? nodes[one].jump : nodes[one].parent
            other = jumps ? nodes[other].jump : nodes[other].parent
        }
        return one
    }

    private func climb(from start: Int, to depth: Int) -> Int {
        var node = start
        while nodes[node].depth > depth {
            node = nodes[nodes[node].jump].depth >= depth ? nodes[node].jump : nodes[node].parent
        }
        return node
    }

    func tips(_ tips: [Int], joining node: Int) -> [Int] {
        guard !tips.contains(where: { isOnLine(node, through: $0) }) else { return tips }
        return tips.filter { !isOnLine($0, through: node) } + [node]
    }

    func junctions(among tips: [Int]) -> [Int] {
        let inOrder = tips.sorted(by: precedes)
        return zip(inOrder, inOrder.dropFirst()).map { junction(of: $0, and: $1) }
    }

    private func precedes(_ one: Int, _ other: Int) -> Bool {
        let junction = junction(of: one, and: other)
        guard junction != one, junction != other else { return one < other }
        let below = nodes[junction].depth + 1
        return climb(from: one, to: below) < climb(from: other, to: below)
    }
}
