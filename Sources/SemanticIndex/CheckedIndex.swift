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

package import BuildServerIntegration
package import Foundation
@preconcurrency package import IndexStoreDB
@_spi(SourceKitLSP) package import LanguageServerProtocol
@_spi(SourceKitLSP) import SKLogging
import SwiftExtensions
import Synchronization
@_spi(SourceKitLSP) import ToolsProtocolsSwiftExtensions

/// Essentially a `DocumentManager` from the `SourceKitLSP` module.
///
/// Protocol is needed because the `SemanticIndex` module is lower-level than the `SourceKitLSP` module.
package protocol InMemoryDocumentManager {
  /// Returns true if the file at the given URI has a different content in the document manager than on-disk. This is
  /// the case if the user made edits to the file but didn't save them yet.
  func fileHasInMemoryModifications(_ uri: DocumentURI) -> Bool
}

package enum IndexCheckLevel {
  /// Consider the index out-of-date only if the source file has been deleted on disk.
  ///
  /// This is usually a good default because: When a file gets modified, it's likely that some of the line:column
  /// locations in it are still correct – eg. if only one line is modified and if lines are inserted/deleted all
  /// locations above are still correct.
  /// For locations that are out of date, showing stale results is one of the best ways of communicating to the user
  /// that the index is out-of-date and that they need to rebuild. We might want to reconsider this default when we have
  /// background indexing.
  case deletedFiles

  /// Consider the index out-of-date if the source file has been deleted or modified on disk.
  case modifiedFiles

  /// Consider the index out-of-date if the source file has been deleted or modified on disk or if there are
  /// in-memory modifications in the given `DocumentManager`.
  case inMemoryModifiedFiles(any InMemoryDocumentManager)
}

struct IndexClosedError: Error, CustomStringConvertible {
  var description: String { "Index has been closed" }
}

/// A wrapper around `IndexStoreDB` that checks if returned symbol occurrences are up-to-date with regard to a
/// `IndexCheckLevel`.
///
/// - SeeAlso: Comment on `IndexOutOfDateChecker`
package final class CheckedIndex {
  private var checker: IndexOutOfDateChecker
  package let unchecked: UncheckedIndex
  private var index: IndexStoreDB {
    get throws {
      guard let underlyingIndexStoreDB = unchecked.underlyingIndexStoreDB else {
        throw IndexClosedError()
      }
      return underlyingIndexStoreDB
    }
  }

  /// Maps the USR of a symbol to its name and the name of all its containers, from outermost to innermost.
  ///
  /// It is important that we cache this because we might find a lot of symbols in the same container for eg. workspace
  /// symbols (eg. consider many symbols in the same C++ namespace). If we didn't cache this value, then we would need
  /// to perform a `primaryDefinitionOrDeclarationOccurrence` lookup for all of these containers, which is expensive.
  ///
  /// Since we don't expect `CheckedIndex` to be outlive a single request it is acceptable to cache these results
  /// without having any invalidation logic (similar to how we don't invalide results cached in
  /// `IndexOutOfDateChecker`).
  ///
  /// ### Examples
  /// If we have
  /// ```swift
  /// struct Foo {}
  /// ``` then
  /// `containerNamesCache[<usr of Foo>]` will be `["Foo"]`.
  ///
  /// If we have
  /// ```swift
  /// struct Bar {
  ///   struct Foo {}
  /// }
  /// ```, then
  /// `containerNamesCache[<usr of Foo>]` will be `["Bar", "Foo"]`.
  private var containerNamesCache: [String: [String]] = [:]

  fileprivate init(unchecked: UncheckedIndex, checkLevel: IndexCheckLevel) {
    self.unchecked = unchecked
    self.checker = IndexOutOfDateChecker(checkLevel: checkLevel)
  }

  /// The USR under which the index records the symbol identified by `usr`.
  ///
  /// sourcekitd's cursor info identifies a member of a synthesized extension, e.g. `sorted()` in `[3, 1].sorted()`, as
  /// `<USR>::SYNTHESIZED::<receiver USR>`, while the index records it as `<USR>`.
  package static func indexedUSR(_ usr: String) -> String {
    guard let separator = usr.range(of: "::SYNTHESIZED::") else {
      return usr
    }
    return String(usr[..<separator.lowerBound])
  }

  @discardableResult
  package func forEachSymbolOccurrence(
    byUSR usr: String,
    roles: SymbolRole,
    _ body: (SymbolOccurrence) -> Bool
  ) throws -> Bool {
    let index = try self.index
    return forEachPreferringUpToDate(
      { index.forEachSymbolOccurrence(byUSR: Self.indexedUSR(usr), roles: roles, $0) },
      body
    )
  }

  package func occurrences(ofUSR usr: String, roles: SymbolRole) throws -> [SymbolOccurrence] {
    return preferringUpToDate(try index.occurrences(ofUSR: Self.indexedUSR(usr), roles: roles))
  }

  package func occurrences(relatedToUSR usr: String, roles: SymbolRole) throws -> [SymbolOccurrence] {
    return preferringUpToDate(try index.occurrences(relatedToUSR: Self.indexedUSR(usr), roles: roles))
  }

  @discardableResult package func forEachCanonicalSymbolOccurrence(
    containing pattern: String,
    anchorStart: Bool,
    anchorEnd: Bool,
    subsequence: Bool,
    ignoreCase: Bool,
    body: (SymbolOccurrence) -> Bool
  ) throws -> Bool {
    let index = try self.index
    return forEachPreferringUpToDate(
      {
        index.forEachCanonicalSymbolOccurrence(
          containing: pattern,
          anchorStart: anchorStart,
          anchorEnd: anchorEnd,
          subsequence: subsequence,
          ignoreCase: ignoreCase,
          body: $0
        )
      },
      body
    )
  }

  @discardableResult package func forEachCanonicalSymbolOccurrence(
    byName name: String,
    body: (SymbolOccurrence) -> Bool
  ) throws -> Bool {
    let index = try self.index
    return forEachPreferringUpToDate({ index.forEachCanonicalSymbolOccurrence(byName: name, body: $0) }, body)
  }

  package func symbols(inFilePath path: String) throws -> [Symbol] {
    guard try self.hasAnyUpToDateUnit(for: DocumentURI(filePath: path, isDirectory: false)) else {
      return []
    }
    return try index.symbols(inFilePath: path)
  }

  /// Returns all unit test symbol in unit files that reference one of the main files in `mainFilePaths`.
  package func unitTests(referencedByMainFiles mainFilePaths: [String]) throws -> [SymbolOccurrence] {
    return preferringUpToDate(try index.unitTests(referencedByMainFiles: mainFilePaths))
  }

  /// Returns all unit test symbols in the index.
  package func unitTests() throws -> [SymbolOccurrence] {
    return preferringUpToDate(try index.unitTests())
  }

  /// Return `true` if a unit file has been indexed for the given file path after its last modification date.
  ///
  /// If `mainFile` is passed, then `url` is a header file that won't have a unit associated with it. `mainFile` is
  ///
  /// This means that at least a single build configuration of this file has been indexed since its last modification.
  /// This method does not care about which target (identified by output path in the index) produced the up-to-date
  /// unit.
  package func hasAnyUpToDateUnit(for uri: DocumentURI, mainFile: DocumentURI? = nil) throws -> Bool {
    return try checker.indexHasUpToDateUnit(for: uri, mainFile: mainFile, index: index)
  }

  /// Return `true` if a unit file with the given output path has been indexed after its last modification date of
  /// `uri`.
  ///
  /// If `outputPath` is `notSupported`, this behaves the same as `hasAnyUpToDateUnit`.
  package func hasUpToDateUnit(
    for uri: DocumentURI,
    mainFile: DocumentURI? = nil,
    outputPath: OutputPath
  ) throws -> Bool {
    switch outputPath {
    case .path(let outputPath):
      return try checker.indexHasUpToDateUnit(for: uri, outputPath: outputPath, index: index)
    case .notSupported:
      return try self.hasAnyUpToDateUnit(for: uri, mainFile: mainFile)
    }
  }

  /// Returns true if the file at the given URI has a different content in the document manager than on-disk. This is
  /// the case if the user made edits to the file but didn't save them yet.
  ///
  /// - Important: This must only be called on a `CheckedIndex` with a `checkLevel` of `inMemoryModifiedFiles`
  package func fileHasInMemoryModifications(_ uri: DocumentURI) -> Bool {
    return checker.fileHasInMemoryModifications(uri)
  }

  /// Determine the modification date of the file at the given location or, if it is a symlink, the maximum modification
  /// time of any hop in the symlink change until the real file.
  ///
  /// This uses the `CheckedIndex`'s  mod date cache, so it doesn't require disk access if the modification date of the
  /// file has already been computed.
  ///
  /// Returns `nil` if the modification date of the file could not be determined.
  package func modificationDate(of uri: DocumentURI) -> Date? {
    switch try? checker.modificationDate(of: uri) {
    case nil, .fileDoesNotExist: return nil
    case .date(let date): return date
    }
  }

  /// Passes the occurrences that `forEach` produces to `body`, dropping ones that are out of date for `checkLevel`.
  ///
  /// Occurrences indexed after their file's last modification are passed right away. The others are passed at the end,
  /// unless the same symbol has an up-to-date occurrence in the same file. A header indexed through several main files
  /// can have records for different versions of its contents.
  @discardableResult
  private func forEachPreferringUpToDate(
    _ forEach: (_ receiver: (SymbolOccurrence) -> Bool) throws -> Bool,
    _ body: (SymbolOccurrence) -> Bool
  ) rethrows -> Bool {
    struct SymbolInFile: Hashable {
      let usr: String
      let path: String
    }
    var symbolsWithUpToDateOccurrence: Set<SymbolInFile> = []
    var outdatedOccurrences: [(key: SymbolInFile, occurrence: SymbolOccurrence)] = []
    return try withoutActuallyEscaping(body) { body in
      var bodyStopped = false
      let finished = try forEach { occurrence in
        guard checker.isUpToDate(occurrence.location) else {
          return true
        }
        let key = SymbolInFile(usr: occurrence.symbol.usr, path: occurrence.location.path)
        guard checker.isIndexedAfterLastModification(occurrence.location) else {
          if !symbolsWithUpToDateOccurrence.contains(key) {
            outdatedOccurrences.append((key, occurrence))
          }
          return true
        }
        symbolsWithUpToDateOccurrence.insert(key)
        if !body(occurrence) {
          bodyStopped = true
          return false
        }
        return true
      }
      guard finished, !bodyStopped else {
        return false
      }
      // With no up-to-date occurrence, every record predates the file's contents and timestamps don't order content
      // versions, so all are kept: positions are often still close, and `#if` variants from other units stay visible.
      for (key, occurrence) in outdatedOccurrences where !symbolsWithUpToDateOccurrence.contains(key) {
        if !body(occurrence) {
          return false
        }
      }
      return true
    }
  }

  private func preferringUpToDate(_ occurrences: [SymbolOccurrence]) -> [SymbolOccurrence] {
    var result: [SymbolOccurrence] = []
    forEachPreferringUpToDate(
      { occurrences.allSatisfy($0) },
      { occurrence in
        result.append(occurrence)
        return true
      }
    )
    return result
  }

  /// If there are any definition occurrences of the given USR, return these.
  /// Otherwise return declaration occurrences.
  package func definitionOrDeclarationOccurrences(ofUSR usr: String) throws -> [SymbolOccurrence] {
    let definitions = try occurrences(ofUSR: usr, roles: [.definition])
    if !definitions.isEmpty {
      return definitions
    }
    return try occurrences(ofUSR: usr, roles: [.declaration])
  }

  /// Find a `SymbolOccurrence` that is considered the primary definition of the symbol with the given USR.
  ///
  /// If the USR has an ambiguous definition, the most important role of this function is to deterministically return
  /// the same result every time.
  package func primaryDefinitionOrDeclarationOccurrence(ofUSR usr: String) throws -> SymbolOccurrence? {
    let result = try definitionOrDeclarationOccurrences(ofUSR: usr).sorted().first
    if result == nil {
      logger.error("Failed to find definition of \(usr) in index")
    }
    return result
  }

  /// The names of all containers the symbol is contained in, from outermost to innermost.
  ///
  /// ### Examples
  /// In the following, the container names of `test` are `["Foo"]`.
  /// ```swift
  /// struct Foo {
  ///   func test() {}
  /// }
  /// ```
  ///
  /// In the following, the container names of `test` are `["Bar", "Foo"]`.
  /// ```swift
  /// struct Bar {
  ///   struct Foo {
  ///     func test() {}
  ///   }
  /// }
  /// ```
  package func containerNames(of symbol: SymbolOccurrence) throws -> [String] {
    // The container name of accessors is the container of the surrounding variable.
    let accessorOf = symbol.relations.filter { $0.roles.contains(.accessorOf) }
    if let primaryVariable = accessorOf.sorted().first {
      if accessorOf.count > 1 {
        logger.fault("Expected an occurrence to an accessor of at most one symbol, not multiple")
      }
      if let primaryVariable = try primaryDefinitionOrDeclarationOccurrence(ofUSR: primaryVariable.symbol.usr) {
        return try containerNames(of: primaryVariable)
      }
    }

    let containers = symbol.relations.filter { $0.roles.contains(.childOf) }
    if containers.count > 1 {
      logger.fault("Expected an occurrence to a child of at most one symbol, not multiple")
    }
    let container = containers.filter { $0.symbol.kind.isContainer }.sorted().first

    guard var containerSymbol = container?.symbol else {
      return []
    }
    if let cached = containerNamesCache[containerSymbol.usr] {
      return cached
    }

    if containerSymbol.kind == .extension,
      let extendedSymbol = try self.occurrences(relatedToUSR: containerSymbol.usr, roles: .extendedBy).first?.symbol
    {
      if let cached = containerNamesCache[extendedSymbol.usr] {
        containerNamesCache[containerSymbol.usr] = cached
        return cached
      }
      containerSymbol = extendedSymbol
    }
    let result: [String]

    // Use `forEachSymbolOccurrence` instead of `primaryDefinitionOrDeclarationOccurrence` to get a symbol occurrence
    // for the container because it can be significantly faster: Eg. when searching for a C++ namespace (such as `llvm`),
    // it may be declared in many files. Finding the canonical definition means that we would need to scan through all
    // of these files. But we expect all all of these declarations to have the same parent container names and we don't
    // care about locations here.
    var containerDefinition: SymbolOccurrence?
    try index.forEachSymbolOccurrence(byUSR: containerSymbol.usr, roles: [.definition, .declaration]) { occurrence in
      containerDefinition = occurrence
      return false  // stop iteration
    }
    // A macro-generated unique name is not something the user wrote or can spell, so leave it out.
    let ownName = Self.isMacroUniqueName(containerSymbol.name) ? [] : [containerSymbol.name]
    if let containerDefinition {
      result = try self.containerNames(of: containerDefinition) + ownName
    } else {
      result = ownName
    }
    containerNamesCache[containerSymbol.usr] = result
    return result
  }

  /// Whether `name` was created by `MacroExpansionContext.makeUniqueName`, e.g. the type that `#Preview` expands
  /// to. Such names are manglings that end in `fMu_` or `fMu<index>_`.
  ///
  /// Keep in sync with `MacroDecl::isUniqueMacroName` in the Swift compiler.
  package static func isMacroUniqueName(_ name: String) -> Bool {
    guard name.hasPrefix("$s") || name.hasPrefix("$e"), name.hasSuffix("_") else {
      return false
    }
    var rest = name.dropLast()
    while let last = rest.last, last.isASCII, last.isNumber {
      rest = rest.dropLast()
    }
    return rest.hasSuffix("fMu")
  }
}

package extension IndexSymbolKind {
  /// Whether symbols of this kind can have members, ie. can be a container whose name is part of
  /// the qualified name of its members.
  var isContainer: Bool {
    switch self {
    case .module, .namespace, .enum, .struct, .class, .protocol, .extension, .union:
      return true
    case .unknown, .namespaceAlias, .macro, .typealias, .function, .variable, .field, .enumConstant,
      .instanceMethod, .classMethod, .staticMethod, .instanceProperty, .classProperty, .staticProperty, .constructor,
      .destructor, .conversionFunction, .parameter, .using, .concept, .commentTag:
      return false
    }
  }
}

/// A wrapper around `IndexStoreDB` that allows the retrieval of a `CheckedIndex` with a specified check level or the
/// access of the underlying `IndexStoreDB`. This makes sure that accesses to the raw `IndexStoreDB` are explicit (by
/// calling `underlyingIndexStoreDB`) and we don't accidentally call into the `IndexStoreDB` when we wanted a
/// `CheckedIndex`.
package final actor UncheckedIndex: Sendable {
  // Ideally, this would be an isolated member instead of a `Mutex`, but that causes issues with the workarounds
  // around https://github.com/swiftlang/swift/issues/75600 when all functions become async.
  private nonisolated let _underlyingIndexStoreDB: Mutex<IndexStoreDB?>
  package nonisolated var underlyingIndexStoreDB: IndexStoreDB? {
    _underlyingIndexStoreDB.withLock { $0 }
  }

  /// Whether the underlying `IndexStoreDB` uses has `useExplicitOutputUnits` enabled and thus needs to receive updates
  /// updates as output paths are added or removed from the project.
  package let usesExplicitOutputPaths: Bool

  /// The set of unit output paths that are currently registered in the underlying `IndexStoreDB`.
  private var unitOutputPaths: Set<String> = []

  package init?(_ index: sending IndexStoreDB?, usesExplicitOutputPaths: Bool) {
    guard let index else {
      return nil
    }
    if usesExplicitOutputPaths {
      // Answer from the units stored by a previous session until the build server reports output paths.
      index.setFilterUnitsByOutputPaths(false)
    }
    self.usesExplicitOutputPaths = usesExplicitOutputPaths
    self._underlyingIndexStoreDB = Mutex(index)
  }

  /// Close the index store, writing it to the `saved` directory on disk.
  package func close() {
    // IndexStoreDB writes the index to disk when the retain count of the `IndexStoreDB` object hits zero. We hope that
    // nobody else still has a reference to `IndexStoreDB` here.
    _underlyingIndexStoreDB.withLock { $0 = nil }
  }

  /// Update the set of output paths that should be considered visible in the project. For example, if a source file is
  /// removed from all targets in the project but remains on disk, this allows the index to start excluding it.
  /// Until the first call, every unit in the index is visible.
  package func setUnitOutputPaths(_ paths: Set<String>) {
    guard usesExplicitOutputPaths else {
      return
    }
    guard let underlyingIndexStoreDB else {
      logger.error("Not setting unit output paths because the index was closed")
      return
    }
    let addedPaths = paths.filter { !unitOutputPaths.contains($0) }
    let removedPaths = unitOutputPaths.filter { !paths.contains($0) }
    underlyingIndexStoreDB.addUnitOutFilePaths(Array(addedPaths), waitForProcessing: false)
    underlyingIndexStoreDB.removeUnitOutFilePaths(Array(removedPaths), waitForProcessing: false)
    self.unitOutputPaths = paths
    underlyingIndexStoreDB.setFilterUnitsByOutputPaths(true)
  }

  package nonisolated func checked(for checkLevel: IndexCheckLevel) -> CheckedIndex {
    return CheckedIndex(unchecked: self, checkLevel: checkLevel)
  }

  package nonisolated func allSymbolNames() throws -> [String] {
    guard let underlyingIndexStoreDB else {
      throw IndexClosedError()
    }
    return underlyingIndexStoreDB.allSymbolNames()
  }

  /// Wait for IndexStoreDB to be updated based on new unit files written to disk.
  package nonisolated func pollForUnitChanges() async {
    guard let underlyingIndexStoreDB else {
      logger.error("Not polling for unit changes because the index was closed")
      return
    }

    await underlyingIndexStoreDB.pollForUnitChanges()
  }

  /// Import the units for the given output paths into indexstore-db. Returns after the import has finished.
  package nonisolated func processUnitsForOutputPaths(_ outputPaths: some Collection<String> & Sendable) async {
    guard let underlyingIndexStoreDB else {
      logger.error("Not processing units for output paths because the index was closed")
      return
    }

    await underlyingIndexStoreDB.processUnitsForOutputPaths(outputPaths)
  }
}

/// Helper class to check if symbols from the index are up-to-date or if the source file has been modified after it was
/// indexed. Modifications include both changes to the file on disk as well as modifications to the file that have not
/// been saved to disk (ie. changes that only live in `DocumentManager`).
///
/// The checker caches mod dates of source files. It should thus not be long lived. Its intended lifespan is the
/// evaluation of a single request.
private struct IndexOutOfDateChecker {
  private let checkLevel: IndexCheckLevel

  /// The last modification time of a file. Can also represent the fact that the file does not exist.
  enum ModificationTime {
    case fileDoesNotExist
    case date(Date)
  }

  /// File paths to whether the document has modifications in `documentManager` that haven't been
  /// saved to disk yet.
  private var fileHasInMemoryModificationsCache: [String: Bool] = [:]

  /// File paths to modification times that have already been computed.
  private var modTimeCache: [String: ModificationTime] = [:]

  /// File paths to whether they exist on the file system.
  private var fileExistsCache: [String: Bool] = [:]

  init(checkLevel: IndexCheckLevel) {
    self.checkLevel = checkLevel
  }

  // MARK: - Public interface

  /// Returns `true` if the source file for the given symbol location exists and has not been modified after it has been
  /// indexed.
  mutating func isUpToDate(_ symbolLocation: SymbolLocation) -> Bool {
    let path = symbolLocation.path
    switch checkLevel {
    case .inMemoryModifiedFiles(let documentManager):
      if fileHasInMemoryModifications(atPath: path, documentManager: documentManager) {
        return false
      }
      fallthrough
    case .modifiedFiles:
      do {
        let sourceFileModificationDate = try modificationDate(atPath: path)
        switch sourceFileModificationDate {
        case .fileDoesNotExist:
          return false
        case .date(let sourceFileModificationDate):
          return sourceFileModificationDate <= symbolLocation.timestamp
        }
      } catch {
        logger.fault("Unable to determine if SymbolLocation is up-to-date: \(error.forLogging)")
        return true
      }
    case .deletedFiles:
      return fileExists(atPath: path)
    }
  }

  /// Returns `true` if the file of the given symbol location has not been modified after the location was indexed.
  mutating func isIndexedAfterLastModification(_ symbolLocation: SymbolLocation) -> Bool {
    guard case .date(let modificationDate) = try? modificationDate(atPath: symbolLocation.path) else {
      return false
    }
    return modificationDate <= symbolLocation.timestamp
  }

  /// Checks if we have a unit that's up to date for the given source file, assuming that the unit in question has been
  /// modified at the date returned by `unitModificationDate`.
  private mutating func unitIsUpToDate(for filePath: DocumentURI, unitModificationDate: () -> Date?) -> Bool {
    switch checkLevel {
    case .inMemoryModifiedFiles(let documentManager):
      if fileHasInMemoryModifications(filePath, documentManager: documentManager) {
        // If there are in-memory modifications to the file, we can't have an up-to-date unit since we only index files
        // on disk.
        return false
      }
      // If there are no in-memory modifications check if there are on-disk modifications.
      fallthrough
    case .modifiedFiles:
      guard let lastUnitDate = unitModificationDate() else {
        return false
      }
      do {
        let sourceModificationDate = try modificationDate(of: filePath)
        switch sourceModificationDate {
        case .fileDoesNotExist:
          return false
        case .date(let sourceModificationDate):
          return sourceModificationDate <= lastUnitDate
        }
      } catch {
        logger.fault("Unable to determine if source file has up-to-date unit: \(error.forLogging)")
        return true
      }
    case .deletedFiles:
      // If we are asked if the index has an up-to-date unit for a source file, we can reasonably assume that this
      // source file exists (otherwise, why are we doing the query at all). Thus, there's nothing to check here.
      return true
    }
  }

  /// Return `true` if a unit file has been indexed for the given file path after its last modification date.
  ///
  /// This means that at least a single build configuration of this file has been indexed since its last modification.
  mutating func indexHasUpToDateUnit(for filePath: DocumentURI, mainFile: DocumentURI?, index: IndexStoreDB) -> Bool {
    return unitIsUpToDate(
      for: filePath,
      unitModificationDate: {
        let filePathStr = orLog("Realpath for up-to-date", { try (mainFile ?? filePath).fileURL?.realpath.filePath })
        guard let filePathStr else {
          return nil
        }
        return index.dateOfLatestUnitFor(filePath: filePathStr)
      }
    )
  }

  /// Return `true` if a unit file has been indexed for the given file path after its last modification date.
  ///
  /// This means that at least a single build configuration of this file has been indexed since its last modification.
  ///
  /// If `mainFile` is passed, then `filePath` is a header file that won't have a unit associated with it. `mainFile` is
  /// assumed to be a file that imports `url`. To check that `url` has an up-to-date unit, check that the latest unit
  /// for `mainFile` is newer than the mtime of the header file at `url`.
  mutating func indexHasUpToDateUnit(for filePath: DocumentURI, outputPath: String, index: IndexStoreDB) -> Bool {
    return unitIsUpToDate(for: filePath, unitModificationDate: { index.dateOfUnitFor(outputPath: outputPath) })
  }

  // MARK: - Cached check primitives

  /// `documentManager` must always be the same between calls to `hasFileInMemoryModifications` since it is not part of
  /// the cache key. This is fine because we always assume the `documentManager` to come from the associated value of
  /// `CheckLevel.imMemoryModifiedFiles`, which is constant.
  private mutating func fileHasInMemoryModifications(
    atPath path: String,
    documentManager: any InMemoryDocumentManager
  ) -> Bool {
    if let cached = fileHasInMemoryModificationsCache[path] {
      return cached
    }
    let hasInMemoryModifications = documentManager.fileHasInMemoryModifications(
      DocumentURI(filePath: path, isDirectory: false)
    )
    fileHasInMemoryModificationsCache[path] = hasInMemoryModifications
    return hasInMemoryModifications
  }

  private mutating func fileHasInMemoryModifications(
    _ uri: DocumentURI,
    documentManager: any InMemoryDocumentManager
  ) -> Bool {
    return fileHasInMemoryModifications(atPath: uri.pseudoPath, documentManager: documentManager)
  }

  /// Returns true if the file at the given URI has a different content in the document manager than on-disk. This is
  /// the case if the user made edits to the file but didn't save them yet.
  ///
  /// - Important: This must only be called on an `IndexOutOfDateChecker` with a `checkLevel` of `inMemoryModifiedFiles`
  mutating func fileHasInMemoryModifications(_ uri: DocumentURI) -> Bool {
    switch checkLevel {
    case .inMemoryModifiedFiles(let documentManager):
      return fileHasInMemoryModifications(uri, documentManager: documentManager)
    case .modifiedFiles, .deletedFiles:
      logger.fault(
        "fileHasInMemoryModifications(at:) must only be called on an `IndexOutOfDateChecker` with check level .inMemoryModifiedFiles"
      )
      return false
    }
  }

  private func modificationDateUncached(of uri: DocumentURI) throws -> ModificationTime {
    do {
      guard let fileURL = uri.fileURL else {
        return .fileDoesNotExist
      }
      return .date(try fileURL.fileModificationDate)
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
      return .fileDoesNotExist
    }
  }

  private mutating func modificationDate(atPath path: String) throws -> ModificationTime {
    if let cached = modTimeCache[path] {
      return cached
    }
    let modTime = try modificationDateUncached(of: DocumentURI(filePath: path, isDirectory: false))
    modTimeCache[path] = modTime
    return modTime
  }

  mutating func modificationDate(of uri: DocumentURI) throws -> ModificationTime {
    return try modificationDate(atPath: uri.pseudoPath)
  }

  private mutating func fileExists(atPath path: String) -> Bool {
    if let cached = fileExistsCache[path] {
      return cached
    }
    let fileExists = FileManager.default.fileExists(atPath: path)
    fileExistsCache[path] = fileExists
    return fileExists
  }
}
