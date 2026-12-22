//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2025 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import Foundation
import IndexStoreDB
@_spi(SourceKitLSP) package import LanguageServerProtocol
@_spi(SourceKitLSP) import SKLogging
@_spi(SourceKitLSP) import SKOptions
import SKUtilities
import SemanticIndex
import SourceKitLSP
import SwiftExtensions
import SwiftSyntax
@_spi(SourceKitLSP) import ToolsProtocolsSwiftExtensions

extension SwiftLanguageService {
  package func inlayHint(_ req: InlayHintRequest) async throws -> [InlayHint] {
    let uri = req.textDocument.uri
    let snapshot = try await latestSnapshot(for: uri)

    if let sourceKitLSPServer = self.sourceKitLSPServer,
      let clientCapabilities = await sourceKitLSPServer.capabilityRegistry?.clientCapabilities,
      !(clientCapabilities.workspace?.inlayHint?.refreshSupport ?? false)
    {
      // The client does not support workspace/inlayHint/refresh.
      // We have to compute inlay hints on every request, because we cannot trigger a refresh when the inlay hints have been recomputed in the background.
      let hints = try await computeInlayHints(snapshot: snapshot, range: req.range)
      return Self.filterInlayHints(hints, in: req.range)
        + (try await computeIfConfigInlayHints(snapshot: snapshot, range: req.range))
    }

    if let hints = await inlayHintManager.getCachedInlayHints(
      swiftLanguageService: self,
      for: snapshot,
      range: req.range
    ) {
      return hints + (try await computeIfConfigInlayHints(snapshot: snapshot, range: req.range))
    }

    // No cached hints are available. The inlay hint manager has scheduled a refresh task if needed, so we can just
    // return an empty response here. The client will trigger another request after the refresh completes, because of
    // the InlayHintRefreshRequest sent in the refresh task.
    return []
  }

  func computeInlayHints(snapshot: DocumentSnapshot, range: Range<Position>?) async throws -> [InlayHint] {
    let typeHints = try await inlayHintManager.computeTypeInlayHints(
      swiftLanguageService: self,
      for: snapshot,
      range: range
    )
    let conformanceHints = await computeProtocolConformanceInlayHints(snapshot: snapshot, range: range)
    // The inlay hint cache expects hints to be sorted by position because it uses binary search for range requests.
    return (typeHints + conformanceHints).sorted { $0.position < $1.position }
  }

  static func filterInlayHints(_ hints: [InlayHint], in range: Range<Position>?) -> [InlayHint] {
    guard let range else {
      return hints
    }
    return hints.filter { range.contains($0.position) }
  }

  private func computeProtocolConformanceInlayHints(
    snapshot: DocumentSnapshot,
    range: Range<Position>?
  ) async -> [InlayHint] {
    guard options.inlayHintsOrDefault.showProtocolConformancesOrDefault else {
      return []
    }
    guard let sourceKitLSPServer else {
      return []
    }
    guard let workspace = await sourceKitLSPServer.workspaceForDocument(uri: snapshot.uri) else {
      return []
    }
    guard let documentManager = try? self.documentManager else {
      return []
    }
    guard let checkedIndex = await workspace.index(checkedFor: .inMemoryModifiedFiles(documentManager)) else {
      return []
    }
    // Avoid using index locations when the file has in-memory modifications, since they may not match the snapshot.
    if checkedIndex.fileHasInMemoryModifications(snapshot.uri) {
      return []
    }

    do {
      let filePath = snapshot.uri.pseudoPath
      var symbols = try checkedIndex.symbols(inFilePath: filePath)
      if symbols.isEmpty, let modifiedIndex = await workspace.index(checkedFor: .modifiedFiles) {
        symbols = try modifiedIndex.symbols(inFilePath: filePath)
      }
      if symbols.isEmpty, let fileURL = snapshot.uri.fileURL {
        let realPath = fileURL.resolvingSymlinksInPath().path
        if realPath != filePath, let modifiedIndex = await workspace.index(checkedFor: .modifiedFiles) {
          symbols = try modifiedIndex.symbols(inFilePath: realPath)
        }
      }
      var hintsByPosition: [Position: [String]] = [:]

      for symbol in symbols {
        guard symbol.kind.isProtocolRequirementImplementationCandidate else {
          continue
        }
        let definitionOccurrences = try checkedIndex.occurrences(ofUSR: symbol.usr, roles: .definition)
        for occurrence in definitionOccurrences {
          guard DocumentURI(filePath: occurrence.location.path, isDirectory: false) == snapshot.uri else {
            continue
          }
          let hintPosition = snapshot.positionOf(
            zeroBasedLine: occurrence.location.line - 1,
            utf8Column: occurrence.location.utf8Column - 1 + symbol.baseIdentifierLengthUTF8
          )
          if let range, !range.contains(hintPosition) {
            continue
          }

          let protocolNames = try protocolConformanceNames(for: occurrence, index: checkedIndex)
          guard !protocolNames.isEmpty else {
            continue
          }
          hintsByPosition[hintPosition, default: []].append(contentsOf: protocolNames)
        }
      }

      return hintsByPosition.map { position, names in
        var seen: Set<String> = []
        let uniqueNames = names.filter { seen.insert($0).inserted }.sorted()
        let label = " \(uniqueNames.joined(separator: ", "))"
        let tooltipNames = uniqueNames.joined(separator: ", ")
        return InlayHint(
          position: position,
          label: .string(label),
          kind: nil,
          textEdits: nil,
          tooltip: .string("Satisfies protocol requirement from \(tooltipNames)")
        )
      }
      .sorted { $0.position < $1.position }
    } catch is CancellationError {
      return []
    } catch {
      logger.error(
        "Failed to compute protocol conformance inlay hints for \(snapshot.uri.forLogging): \(error.forLogging)"
      )
      return []
    }
  }

  private func protocolConformanceNames(for occurrence: SymbolOccurrence, index: CheckedIndex) throws -> [String] {
    var names: [String] = []
    for relation in occurrence.relations where relation.roles.contains(.overrideOf) {
      guard let baseOccurrence = try index.primaryDefinitionOrDeclarationOccurrence(ofUSR: relation.symbol.usr) else {
        continue
      }
      let protocolContainers = baseOccurrence.relations.filter { relation in
        relation.roles.contains(.childOf) && relation.symbol.kind == .protocol
      }
      names.append(contentsOf: protocolContainers.map(\.symbol.name))
    }
    return names
  }

  private func computeIfConfigInlayHints(
    snapshot: DocumentSnapshot,
    range: Range<Position>?
  ) async throws -> [InlayHint] {
    let syntaxTree = await syntaxTreeManager.syntaxTree(for: snapshot)
    let absoluteRange = range.map { snapshot.absolutePositionRange(of: $0) }
    let ifConfigDecls = IfConfigCollector.collectIfConfigDecls(in: syntaxTree, range: absoluteRange)
    return ifConfigDecls.compactMap { (ifConfigDecl) -> InlayHint? in
      // Do not show inlay hints for if config clauses that have a `#elseif` of `#else` clause since it is unclear which
      // `#if`, `#elseif`, or `#else` clause the `#endif` now refers to.
      guard let condition = ifConfigDecl.clauses.only?.condition else {
        return nil
      }
      guard !ifConfigDecl.poundEndif.trailingTrivia.contains(where: { $0.isComment }) else {
        // If a comment already exists (eg. because the user inserted it), don't show an inlay hint.
        return nil
      }
      let hintPosition = snapshot.position(of: ifConfigDecl.poundEndif.endPositionBeforeTrailingTrivia)
      let label = " // \(condition.trimmedDescription)"
      return InlayHint(
        position: hintPosition,
        label: .string(label),
        kind: .type,  // For the lack of a better kind, pretend this comment is a type
        textEdits: [TextEdit(range: Range(hintPosition), newText: label)],
        tooltip: .string("Condition of this conditional compilation clause")
      )
    }
  }
}

private class IfConfigCollector: SyntaxVisitor {
  private var ifConfigDecls: [IfConfigDeclSyntax] = []
  private let range: Range<AbsolutePosition>?

  init(viewMode: SyntaxTreeViewMode, range: Range<AbsolutePosition>?) {
    self.range = range
    super.init(viewMode: viewMode)
  }

  override func visit(_ node: IfConfigDeclSyntax) -> SyntaxVisitorContinueKind {
    if let range, !range.overlaps(node.range) {
      return .skipChildren
    }
    ifConfigDecls.append(node)

    return .visitChildren
  }

  static func collectIfConfigDecls(
    in tree: some SyntaxProtocol,
    range: Range<AbsolutePosition>?
  ) -> [IfConfigDeclSyntax] {
    let visitor = IfConfigCollector(viewMode: .sourceAccurate, range: range)
    visitor.walk(tree)
    return visitor.ifConfigDecls
  }
}

private extension IndexSymbolKind {
  var isProtocolRequirementImplementationCandidate: Bool {
    switch self {
    case .instanceMethod, .classMethod, .staticMethod, .instanceProperty, .classProperty, .staticProperty,
      .constructor, .conversionFunction, .typealias:
      return true
    case .unknown, .module, .namespace, .namespaceAlias, .macro, .enum, .struct, .class, .protocol, .extension, .union,
      .function, .variable, .field, .enumConstant, .destructor, .parameter, .using, .concept, .commentTag:
      return false
    }
  }
}

private extension Symbol {
  var baseIdentifierLengthUTF8: Int {
    let baseName = String(name.prefix(while: { $0 != "(" }))
    if baseName.isEmpty {
      return name.utf8.count
    }
    return baseName.utf8.count
  }
}
