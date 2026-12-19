//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2020 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import Foundation
@_spi(SourceKitLSP) package import LanguageServerProtocol
@_spi(SourceKitLSP) import SKLogging
import SourceKitD
import SourceKitLSP
import SwiftBasicFormat
import ToolchainRegistry

extension SwiftLanguageService {
  package func completion(_ req: CompletionRequest) async throws -> CompletionList {
    let snapshot = try documentManager.latestSnapshot(req.textDocument.uri)

    // Clamp an out-of-range request position (eg. if the editor's document is out of sync) to the closest valid
    // position, so that the completion position computed from it is never after the cursor.
    let cursorIndex = snapshot.index(of: req.position)
    let cursorPosition = snapshot.position(of: cursorIndex)
    let completionPos = await adjustPositionToStartOfIdentifier(cursorPosition, in: snapshot)
    let tree = await syntaxTreeManager.syntaxTree(for: snapshot)
    let requestContext = CompletionRequestContext(position: cursorPosition, snapshot: snapshot, tree: tree)
    let filterText = String(snapshot.text[snapshot.index(of: completionPos)..<cursorIndex])

    let compileCommand = await compileCommand(for: snapshot.uri, fallbackAfterTimeout: false)

    if let supportedFeatures = await toolchain.supportedSwiftFeatures,
      let completionList = PackageManifestFeatureSupport.completion(
        in: snapshot,
        syntaxTree: tree,
        position: req.position,
        supportedFeatures: supportedFeatures
      )
    {
      return completionList
    }

    let inferredIndentationWidth = BasicFormat.inferIndentation(of: await syntaxTreeManager.syntaxTree(for: snapshot))

    return try await CodeCompletionSession.completionList(
      sourcekitd: sourcekitd,
      snapshot: snapshot,
      options: options,
      indentationWidth: inferredIndentationWidth,
      completionPosition: completionPos,
      requestContext: requestContext,
      compileCommand: compileCommand,
      clientCapabilities: capabilityRegistry.clientCapabilities,
      clientSupportsExtendedCompletionItems: capabilityRegistry.clientSupportsExtendedCompletionItems,
      clientSupportsSourceKitPlaceholders: capabilityRegistry.clientSupportsSourceKitPlaceholdersInCompletion,
      filterText: filterText
    )
  }

  package func completionItemResolve(_ req: CompletionItemResolveRequest) async throws -> CompletionItem {
    return try await CodeCompletionSession.completionItemResolve(
      item: req.item,
      sourcekitd: sourcekitd,
      clientSupportsExtendedCompletionItems: capabilityRegistry.clientSupportsExtendedCompletionItems
    )
  }
}
