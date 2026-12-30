# LSP Extensions

SourceKit-LSP extends the LSP protocol in the following ways.

To enable some of these extensions, the client needs to communicate that it can support them. To do so, it should pass a dictionary for the `capabilities.experimental` field in the `initialize` request. For each capability to enable, it should pass an entry as follows.

```json
"<capabilityName>": {
  "supported": true
}
```

## `PublishDiagnosticsClientCapabilities`

Added field (this is an extension from clangd that SourceKit-LSP re-exposes):

```ts
/**
 * Requests that SourceKit-LSP send `Diagnostic.codeActions`.
 */
codeActionsInline?: bool
```

## `Diagnostic`

Added field (this is an extension from clangd that SourceKit-LSP re-exposes):

```ts
/**
 * All the code actions that address this diagnostic.
 */
codeActions: CodeAction[]?
```

## `DiagnosticRelatedInformation`

Added field (this is an extension from clangd that SourceKit-LSP re-exposes):

```ts
/**
 * All the code actions that address the parent diagnostic via this note.
 */
codeActions: CodeAction[]?
```

## `CallHierarchyItem` and `TypeHierarchyItem`

For items returned by SourceKit-LSP, `data` contains a `SourceKitSymbolIdentifier`. `callHierarchy/incomingCalls`, `callHierarchy/outgoingCalls`, `typeHierarchy/supertypes` and `typeHierarchy/subtypes` only use `data` to identify the symbol, so a client that already knows a symbol's USR can construct an item without `textDocument/prepareCallHierarchy` or `textDocument/prepareTypeHierarchy`. The remaining fields of such an item are required by LSP but are not used by SourceKit-LSP.

A type hierarchy item declared in a binary module is located in its generated interface if the client supports `workspace/getReferenceDocument`. Its range is the start of the interface; the position of the symbol can be resolved by sending `workspaceSymbol/resolve` with a `WorkspaceSymbol` whose `location` is the item's `uri` and whose `data` is the item's `data`.

```ts
/**
 * Identifies a symbol in the index of a SourceKit-LSP workspace.
 *
 * Clients may construct it themselves. SourceKit-LSP ignores unknown fields; clients should preserve fields they
 * don't know when passing a server-provided value back.
 */
export interface SourceKitSymbolIdentifier {
  /** The USR of the symbol. */
  usr: string;

  /** Any document in the workspace whose index should be queried. Only used to select the workspace. */
  uri: DocumentURI;
}
```

## Semantic token modifiers

Added the following cases from clangd

```ts
deduced = 'deduced'
virtual = 'virtual'
dependentName = 'dependentName'
usedAsMutableReference = 'usedAsMutableReference'
usedAsMutablePointer = 'usedAsMutablePointer'
constructorOrDestructor = 'constructorOrDestructor'
userDefined = 'userDefined'
functionScope = 'functionScope'
classScope = 'classScope'
fileScope = 'fileScope'
globalScope = 'globalScope'
```

Added case

```ts
/**
 * Marks a token as a parameter label in a function signature or call.
 */
parameterLabel = 'parameterLabel'
```

## Semantic token types

Added the following cases from clangd

```ts
bracket = 'bracket'
label = 'label'
concept = 'concept'
unknown = 'unknown'
```

Added case

```ts
/**
 * An identifier that hasn't been further classified
 */
identifier = 'identifier'
```

## `textDocument/completion`

Added field:

```ts
/**
 * Options to control code completion behavior in Swift
 */
sourcekitlspOptions?: SKCompletionOptions;
```

with

```ts
interface SKCompletionOptions {
  /**
   * The maximum number of completion results to return, or `null` for unlimited.
   */
  maxResults?: int;
}
```

Added field on returned completion items:

The `data` field of a returned `CompletionItem` carries SourceKit-specific metadata. Its client-facing shape is:

```ts
interface SourceKitCompletionItemData {
  /**
   * The module that defines the completion (sourcekitd's `key.modulename`).
   */
  module?: string;

  /**
   * Groups overloads of the same declaration (sourcekitd's `key.group_id`).
   */
  groupID?: int;

  /**
   * Whether the completion comes from a system module (sourcekitd's `key.is_system`).
   */
  isSystem?: bool;

  /**
   * Whether the completion has an associated diagnostic (sourcekitd's `key.has_diagnostic`).
   */
  hasDiagnostic?: bool;

  /**
   * The annotated-description XML for the completion's label, as produced by sourcekitd.
   */
  annotatedDescription?: string;

  /**
   * The annotated-description XML for the completion's type name, as produced by sourcekitd.
   */
  annotatedTypeName?: string;

  /**
   * The semantic score that sourcekitd assigned to this completion (sourcekitd's
   * `key.semantic_score`), indicating how relevant the completion is in the current context.
   */
  semanticScore?: double;

  /**
   * The USRs associated with the completion (sourcekitd's `key.associated_usrs`).
   * Populated during `completionItem/resolve`.
   */
  associatedUSRs?: string[];

  /**
   * The completion's brief documentation (sourcekitd's `key.doc.brief`).
   * Populated during `completionItem/resolve`.
   */
  docBrief?: string;

  /**
   * The completion's full doc-comment XML (sourcekitd's `key.doc.full_as_xml`).
   * Populated during `completionItem/resolve`.
   */
  docFullAsXML?: string;

  /**
   * The diagnostic associated with the completion, if any.
   * Populated during `completionItem/resolve` when `hasDiagnostic` is set.
   */
  diagnostic?: SourceKitCompletionItemDiagnostic;
}
```

with

```ts
interface SourceKitCompletionItemDiagnostic {
  /**
   * The severity of the diagnostic.
   */
  severity?: DiagnosticSeverity;

  /**
   * The diagnostic message.
   */
  message: string;
}
```

`data` may also contain server-internal routing fields used to resolve the item in a subsequent
`completionItem/resolve` request. Clients should ignore any keys they do not recognize.

## `sourcekit/textDocument/doccDocumentation`

Request that generates documentation for a symbol at a given cursor location.

> [!NOTE]
> This request was previously named `textDocument/doccDocumentation`. The old name is still accepted for backward compatibility.

Primarily designed to support live preview of Swift documentation in editors.

This request looks up the nearest documentable symbol (if any) at a given cursor location within
a text document and returns a `DoccDocumentationResponse`. The response contains a string
representing single JSON encoded DocC RenderNode. This RenderNode can then be rendered in an
editor via https://github.com/swiftlang/swift-docc-render.

The position may be omitted for documentation within DocC markdown and tutorial files as they
represent a single documentation page. It is only required for generating documentation within
Swift files as they usually contain multiple documentable symbols.

Documentation can fail to be generated for a number of reasons. The most common of which being
that no documentable symbol could be found. In such cases the request will fail with a request
failed LSP error code (-32803) that contains a human-readable error message. This error message can
be displayed within the live preview editor to indicate that something has gone wrong.

At the moment this request is only available on macOS and Linux. SourceKit-LSP will advertise
`sourcekit/textDocument/doccDocumentation` in its experimental server capabilities if it supports it.

- params: `DoccDocumentationParams`
- result: `DoccDocumentationResponse`

```ts
export interface DoccDocumentationParams {
  /**
   * The document to generate documentation for.
   */
  textDocument: TextDocumentIdentifier;

  /**
   * The cursor position within the document. (optional)
   *
   * This parameter is only used in Swift files to determine which symbol to render.
   * The position is ignored for markdown and tutorial documents.
   */
  position?: Position;
}

export interface DoccDocumentationResponse {
  /**
   * The JSON encoded RenderNode that can be rendered by swift-docc-render.
   */
  renderNode: string;
}
```

## `sourcekit/textDocument/inactiveRegions`

Request that returns the regions of a document that are excluded from compilation by conditional compilation
directives, such as the bodies of inactive `#if` clauses. Editors typically render these regions dimmed.

The conditions are evaluated against the document's build settings. While SourceKit-LSP only has fallback build
settings for the document, the result is empty. Clients should send the request again when they receive a
`workspace/diagnostic/refresh` request, which SourceKit-LSP sends when the build settings of a document change.

SourceKit-LSP will advertise `sourcekit/textDocument/inactiveRegions` in its experimental server capabilities if it
supports it.

- params: `InactiveRegionsParams`
- result: `InactiveRegionsResponse`

```ts
export interface InactiveRegionsParams {
  /**
   * The document to compute inactive regions for.
   */
  textDocument: TextDocumentIdentifier;
}

export interface InactiveRegionsResponse {
  /**
   * The inactive regions in the document, in source order.
   */
  regions: Range[];
}
```

## `textDocument/symbolInfo`

Request for semantic information about the symbol at a given location.

This request looks up the symbol (if any) at a given text document location and returns
SymbolDetails for that location, including information such as the symbol's USR. The symbolInfo
request is not primarily designed for editors, but instead as an implementation detail of how
one LSP implementation (e.g. SourceKit) gets information from another (e.g. clangd) to use in
performing index queries or otherwise implementing the higher level requests such as definition.

This request is an extension of the `textDocument/symbolInfo` request defined by clangd.

- params: `SymbolInfoParams`
- result: `SymbolDetails[]`


```ts
export interface SymbolInfoParams {
  /**
   * The document in which to lookup the symbol location.
   */
  textDocument: TextDocumentIdentifier;

  /**
   * The document location at which to lookup symbol information.
   */
  position: Position;
}

interface ModuleInfo {
  /**
   * The name of the module in which the symbol is defined.
   */
  moduleName: string;

  /**
   * If the symbol is defined within a subgroup of a module, the name of the group. Otherwise `nil`.
   */
  groupName?: string;
}

interface SymbolDetails {
  /**
   * The name of the symbol, if any.
   */
  name?: string;

  /**
   * The name of the containing type for the symbol, if any.
   *
   * For example, in the following snippet, the `containerName` of `foo()` is `C`.
   *
   * ```c++
   * class C {
   *   void foo() {}
   * }
   */
  containerName?: string;

  /**
   * The USR of the symbol, if any.
   */
  usr?: string;

  /**
   * Best known declaration or definition location without global knowledge.
   *
   * For a local or private variable, this is generally the canonical definition location -
   * appropriate as a response to a `textDocument/definition` request. For global symbols this is
   * the best known location within a single compilation unit. For example, in C++ this might be
   * the declaration location from a header as opposed to the definition in some other
   * translation unit.
   */
  bestLocalDeclaration?: Location;

  /**
   * The kind of the symbol
   */
  kind?: SymbolKind;

  /**
   * Whether the symbol is a dynamic call for which it isn't known which method will be invoked at runtime. This is
   * the case for protocol methods and class functions.
   *
   * Optional because `clangd` does not return whether a symbol is dynamic.
   */
  isDynamic?: bool;

  /**
   * Whether this symbol is defined in the SDK or standard library.
   *
   * This property only applies to Swift symbols
   */
  isSystem?: bool;

  /**
   * If the symbol is dynamic, the USRs of the types that might be called.
   *
   * This is relevant in the following cases
   * ```swift
   * class A {
   *   func doThing() {}
   * }
   * class B: A {}
   * class C: B {
   *   override func doThing() {}
   * }
   * class D: A {
   *   override func doThing() {}
   * }
   * func test(value: B) {
   *   value.doThing()
   * }
   * ```
   *
   * The USR of the called function in `value.doThing` is `A.doThing` (or its
   * mangled form) but it can never call `D.doThing`. In this case, the
   * receiver USR would be `B`, indicating that only overrides of subtypes in
   * `B` may be called dynamically.
   */
  receiverUsrs?: string[];

  /**
   * If the symbol is defined in a module that doesn't have source information associated with it, the name and group
   * and group name that defines this symbol.
   *
   * This property only applies to Swift symbols.
   */
  systemModule?: ModuleInfo;
}
```

## `sourcekit/textDocument/tests`

Request that returns symbols for all the test classes and test methods within a file.

> [!NOTE]
> This request was previously named `textDocument/tests`. The old name is still accepted for backward compatibility.

- params: `DocumentTestsParams`
- result: `TestItem[]`

```ts
interface TestTag {
  /**
   * ID of the test tag. `TestTag` instances with the same ID are considered to be identical.
   */
  id: string;
}

/**
 * A test item that can be shown an a client's test explorer or used to identify tests alongside a source file.
 *
 * A `TestItem` can represent either a test suite or a test itself, since they both have similar capabilities.
 *
 * This type matches the `TestItem` type in Visual Studio Code to a fair degree.
 */
interface TestItem {
  /**
   * Identifier for the `TestItem`.
   *
   * This identifier uniquely identifies the test case or test suite. It can be used to run an individual test (suite).
   */
  id: string;

  /**
   * Display name describing the test.
   */
  label: string;

  /**
   * Optional description that appears next to the label.
   */
  description?: string;

  /**
   * A string that should be used when comparing this item with other items.
   *
   * When `nil` the `label` is used.
   */
  sortText?: string;

  /**
   * Whether the test is disabled.
   */
  disabled: bool;

  /**
   * The type of test, eg. the testing framework that was used to declare the test.
   */
  style: string;

  /**
   * The location of the test item in the source code.
   */
  location: Location;

  /**
   * The children of this test item.
   *
   * For a test suite, this may contain the individual test cases or nested suites.
   */
  children: TestItem[];

  /**
   * Tags associated with this test item.
   */
  tags: TestTag[];
}

export interface DocumentTestsParams {
  /**
   * The text document.
  */
  textDocument: TextDocumentIdentifier;
}
```

## `sourcekit/isIndexing`

Request from the client to the server querying whether SourceKit-LSP is currently performing an background indexing tasks, including target preparation.

> [!NOTE]
> This request was previously named `sourceKit/_isIndexing`. The old name is still accepted for backward compatibility.

> [!IMPORTANT]
> This request is experimental and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.

- params: `IsIndexingParams`
- result: `IsIndexingResult`

```ts
export interface IsIndexingParams {}

export interface IsIndexingResult {
  /**
   * Whether SourceKit-LSP is currently performing an indexing task.
   */
  indexing: boolean;
}
```

## `sourcekit/workspace/symbolInfo`

Request that returns structured location information for a list of exact symbol names.

Unlike the standard `workspace/symbol` request (which accepts a fuzzy query string), this request takes exact names — typically obtained from `sourcekit/workspace/symbolNames` — and returns all index occurrences for each name across every workspace.

For each name the response contains zero or more `WorkspaceSymbolItem` values:
- Source-file symbols carry a `SymbolInformation` with a `file://` URI and the exact position.
- SDK/stdlib symbols carry a `WorkspaceSymbol` with `location: .uri(...)` pointing at a `sourcekit-lsp://generated-swift-interface` reference-document URL (no range). Its `data` is a `SourceKitWorkspaceSymbolData` (see below). Call `workspaceSymbol/resolve` to fill in the exact `Location` range within the generated interface and `sourcekit/workspace/getReferenceDocument` to retrieve the interface's contents. The client must advertise both `workspace.symbol.resolveSupport` and the `sourcekit/workspace/getReferenceDocument` capability; without them, the raw `file://` URI of the `.swiftinterface`/`.swiftmodule` file is returned as `SymbolInformation` instead.

Every requested name is present in the response as a flat array; items carry their name in the `name` field of the `SymbolInformation` or `WorkspaceSymbol`.

A name containing `.` or `::`, such as one returned by `sourcekit/workspace/symbolNames` with a `containerName`, is resolved as a qualified name. It must spell every enclosing container and is compared case-sensitively and with the separator it was written with, so `Container.init(_:)` does not resolve to `Outer.Container.init(_:)` and `Foo::bar` does not resolve to a Swift `Foo.bar`. The items for a qualified name carry the qualified name in their `name` field.

> [!IMPORTANT]
> This request is experimental and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.

- params: `WorkspaceSymbolInfoParams`
- result: `WorkspaceSymbolInfoResult`

```ts
export interface WorkspaceSymbolInfoParams {
  /**
   * Symbol names to resolve. A name containing `.` or `::` is resolved as a fully-qualified name.
   */
  names: string[];
}

export interface WorkspaceSymbolInfoResult {
  /**
   * Flat list of all symbols matching the requested names.
   * Each item carries the symbol name in its `name` field.
   */
  results: WorkspaceSymbolItem[];
}

/**
 * For SDK/stdlib symbols, `WorkspaceSymbol.data` contains the following data.
 */
export interface SourceKitWorkspaceSymbolData {
  /**
   * The USR of the symbol, used by `workspaceSymbol/resolve` to find the symbol's position within the generated
   * interface.
   */
  usr: string;

  /** The `.swiftinterface`/`.swiftmodule` file the symbol is declared in. */
  interfaceURI?: DocumentURI;

  /** The fully-qualified module name recorded in the index (e.g. `Swift.String`). */
  moduleName?: string;
}
```

## `sourcekit/workspace/symbolNames`

Request that returns the flat, deduplicated list of every symbol name in the workspace index, including names from indexed system modules (stdlib, SDK frameworks).

Clients use this list to drive a local search UI (fuzzy matching, prefix filtering, etc.) without a round-trip per keystroke. After the user selects a name, send a `sourcekit/workspace/symbolInfo` request to resolve it to concrete locations.

When `containerName` is set, the response instead lists the fully-qualified names of the members of the named container(s), which lets a client filter a qualified query such as `Container.val` locally. Every name in the response can be passed verbatim to `sourcekit/workspace/symbolInfo`.

> [!IMPORTANT]
> This request is experimental and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.

- params: `WorkspaceSymbolNamesParams`
- result: `WorkspaceSymbolNamesResult`

```ts
export interface WorkspaceSymbolNamesParams {
  /**
   * When set, the response contains the fully-qualified names of the members of the container(s) named by this
   * value instead of every symbol name in the workspace.
   *
   * The value may name a chain of containers separated by `.` or `::`, e.g. `Outer.Inner`. The innermost name must
   * match a container name in full, and the enclosing names are matched as a suffix of the container's chain, all
   * case-insensitively, so `Inner` also matches a container declared as `Outer.Inner`.
   *
   * The value need not be a name the server returned: it is typically the text a user typed before the last separator
   * of a qualified query, such as `container` for `container.val`.
   *
   * Only the direct members of the container and its extensions are returned, never the container itself. Inherited
   * members and accessors are not included.
   */
  containerName?: string;
}

export interface WorkspaceSymbolNamesResult {
  /**
   * Flat, deduplicated list of all symbol names in the workspace index,
   * including names from system modules (stdlib, SDK), or the fully-qualified
   * names of a container's members if `containerName` was set.
   */
  names: string[];
}
```

## `sourcekit/workspace/symbolsForUSRs`

Request that looks up symbols by USR in the index of every workspace.

The response contains one `WorkspaceSymbol` for each USR, located at its primary definition or declaration, in the order of the requested USRs and without duplicates. USRs that the index doesn't know are omitted. Every symbol's `data` is a `SourceKitWorkspaceSymbolData` (see `sourcekit/workspace/symbolInfo`) carrying its USR, which tells the client which requested USR it answers, since unknown USRs are omitted, and lets `workspaceSymbol/resolve` locate symbols declared in a module interface. Source symbols have a `Location`. Symbols declared in a module interface are located like those from `sourcekit/workspace/symbolInfo`: at a `sourcekit-lsp://generated-swift-interface` reference document without a range if the client supports `workspace.symbol.resolveSupport` and `sourcekit/workspace/getReferenceDocument`, otherwise at the `.swiftinterface`/`.swiftmodule` file.

SourceKit-LSP will advertise `sourcekit/workspace/symbolsForUSRs` in its experimental server capabilities if it supports it.

> [!IMPORTANT]
> This request is experimental and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.

- params: `WorkspaceSymbolsForUSRsParams`
- result: `WorkspaceSymbol[]`

```ts
export interface WorkspaceSymbolsForUSRsParams {
  /** The USRs of the symbols to look up. */
  usrs: string[];
}
```

## `sourcekit/window/didChangeActiveDocument`

Notification from the client to the server, telling SourceKit-LSP which document is the currently active primary document.

This notification should only be called for documents that the editor has opened in SourceKit-LSP using the `textDocument/didOpen` notification.

By default, SourceKit-LSP infers the currently active editor document from the last document that received a request.
If the client supports active reporting of the currently active document, it should check for the
`sourcekit/window/didChangeActiveDocument` experimental server capability. If that capability is present, it should respond with
the `sourcekit/window/didChangeActiveDocument` experimental client capability and send this notification whenever the currently
active document changes.

> [!NOTE]
> This notification was previously named `window/didChangeActiveDocument`. The old name is still accepted for backward compatibility.

- params: `DidChangeActiveDocumentParams`

```ts
export interface DidChangeActiveDocumentParams {
  /**
   * The document that is being displayed in the active editor or `null` to indicate that either no document is active
   * or that the currently open document is not handled by SourceKit-LSP.
   */
  textDocument?: TextDocumentIdentifier;
}
```

## `window/logMessage`

Added fields:

```ts
/**
 * Asks the client to log the message to a log with this name, to organize log messages from different aspects (eg. general logging vs. logs from background indexing).
 *
 * Clients may ignore this parameter and add the message to the global log
 */
logName?: string;


/**
 * If specified, allows grouping log messages that belong to the same originating task together instead of logging
 * them in chronological order in which they were produced.
 *
 * LSP Extension guarded by the experimental `structured-logs` feature.
 */
structure?: StructuredLogBegin | StructuredLogReport | StructuredLogEnd;
```

With

```ts
/**
 * Indicates the beginning of a new task that may receive updates with `StructuredLogReport` or `StructuredLogEnd`
 * payloads.
 */
export interface StructuredLogBegin {
  kind: 'begin';

  /**
   * A succinct title that can be used to describe the task that started this structured.
   */
  title: string;

  /**
   * A unique identifier, identifying the task this structured log message belongs to.
   */
  taskID: string;
}


/**
 * Adds a new log message to a structured log without ending it.
 */
export interface StructuredLogReport {
  kind: 'report';
}

/**
 * Ends a structured log. No more `StructuredLogReport` updates should be sent for this task ID.
 *
 * The task ID may be re-used for new structured logs by beginning a new structured log for that task.
 */
export interface StructuredLogEnd {
  kind: 'end';
}
```

## `sourcekit/workspace/setOptions`

Request to modify runtime options of SourceKit-LSP.

Any options not specified in this request will be left as-is.

> [!NOTE]
> This request was previously named `workspace/_setOptions`. The old name is still accepted for backward compatibility.

> [!IMPORTANT]
> This request is experimental, guarded behind the `set-options-request` experimental feature, and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.

- params: `SetOptionsParams`
- result: `void`

```ts
export interface SetOptionsParams {
  /**
   * `true` to pause background indexing or `false` to resume background indexing.
   */
  backgroundIndexingPaused?: bool;
}
```

## `sourcekit/workspace/sourceKitOptions`

Request from the client to the server to retrieve the compiler arguments that SourceKit-LSP uses to process the document.

This request does not require the document to be opened in SourceKit-LSP. This is also why it has the `workspace/` instead of the `textDocument/` prefix.

> [!NOTE]
> This request was previously named `workspace/_sourceKitOptions`. The old name is still accepted for backward compatibility.

> [!IMPORTANT]
> This request is experimental, guarded behind the `sourcekit-options-request` experimental feature, and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.


- params: `SourceKitOptionsRequest`
- result: `SourceKitOptionsResult`

```ts
export interface SourceKitOptionsRequest {
  /**
   * The document to get options for
   */
  textDocument: TextDocumentIdentifier;

  /**
   * If specified, explicitly request the compiler arguments when interpreting the document in the context of the given
   * target.
   *
   * The target URI must match the URI that is used by the BSP server to identify the target. This option thus only
   * makes sense to specify if the client also controls the BSP server.
   *
   * When this is `null`, SourceKit-LSP returns the compiler arguments it uses when the document is opened in the
   * client, ie. it infers a canonical target for the document.
   */
  target?: DocumentURI;

  /**
   * Whether SourceKit-LSP should ensure that the document's target is prepared before returning build settings.
   *
   * There is a tradeoff whether the target should be prepared: Preparing a target may take significant time but if the
   * target is not prepared, the build settings might eg. refer to modules that haven't been built yet.
   */
  prepareTarget: bool;

  /**
   * If set to `true` and build settings could not be determined within a timeout (see `buildSettingsTimeout` in the
   * SourceKit-LSP configuration file), this request returns fallback build settings.
   *
   * If set to `true` the request only finishes when build settings were provided by the build server.
   */
  allowFallbackSettings: bool
}

/**
 * The kind of options that were returned by the `workspace/_sourceKitOptions` request, ie. whether they are fallback
 * options or the real compiler options for the file.
 */
export namespace SourceKitOptionsKind {
  /**
   * The SourceKit options are known to SourceKit-LSP and returned them.
   */
  export const normal = "normal"

  /**
   * SourceKit-LSP was unable to determine the build settings for this file and synthesized fallback settings.
   */
  export const fallback = "fallback"
}

export interface SourceKitOptionsResult {
  /**
   * The compiler options required for the requested file.
   */
  compilerArguments: string[];

  /**
   * The working directory for the compile command.
   */
  workingDirectory?: string;

  /**
   * Whether SourceKit-LSP was able to determine the build settings or synthesized fallback settings.
   */
  kind: SourceKitOptionsKind;

  /**
   * - `true` If the request requested the file's target to be prepared and the target needed preparing
   * - `false` If the request requested the file's target to be prepared and the target was up to date
   * - `nil`: If the request did not request the file's target to be prepared or the target  could not be prepared for
   * other reasons
   */
  didPrepareTarget?: bool

  /**
   * Additional data that the BSP server returned in the `textDocument/sourceKitOptions` BSP request. This data is not
   * interpreted by SourceKit-LSP.
   */
  data?: LSPAny

  /**
   * The target SourceKit-LSP used to look up the compiler arguments, identified by the URI the BSP server uses for it.
   *
   * This is the requested target, or the target SourceKit-LSP inferred for the document, which can be the target of a
   * file that includes it. When `kind` is `fallback`, the build server didn't provide arguments for it. `nil` if
   * SourceKit-LSP found no target for the document.
   */
  target?: DocumentURI
}
```

## `sourcekit/workspace/outputPaths`

Request from the client to the server to retrieve the output paths of a target (see the `buildTarget/outputPaths` BSP request).

This request will only succeed if the build server supports the `buildTarget/outputPaths` request.

> [!NOTE]
> This request was previously named `workspace/_outputPaths`. The old name is still accepted for backward compatibility.

> [!IMPORTANT]
> This request is experimental, guarded behind the `output-paths-request` experimental feature, and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.


- params: `OutputPathsRequest`
- result: `OutputPathsResult`

```ts
export interface OutputPathsRequest {
  /**
   * The target whose output file paths to get.
   */
  target: DocumentURI;

  /**
   * The URI of the workspace to which the target belongs.
   */
  workspace: DocumentURI;
}

export interface OutputPathsResult {
  /**
   * The output paths for all source files in the target
   */
  outputPaths: string[];
}
```

## `sourcekit/workspace/getReferenceDocument`

Request from the client to the server asking for contents of a URI having a custom scheme.
For example: "sourcekit-lsp:"

Enable the experimental client capability `"sourcekit/workspace/getReferenceDocument"` so that the server responds with reference document URLs for certain requests or commands whenever possible.

> [!NOTE]
> This request was previously named `workspace/getReferenceDocument`. The old name is still accepted for backward compatibility.

- params: `GetReferenceDocumentParams`

- result: `GetReferenceDocumentResponse`

```ts
export interface GetReferenceDocumentParams {
  /**
   * The `DocumentUri` of the custom scheme url for which content is required
   */
  uri: DocumentUri;
}

/**
 * Response containing `content` of `GetReferenceDocumentRequest`
 */
export interface GetReferenceDocumentResult {
  content: string;
}
```

## `sourcekit/workspace/peekDocuments`

Request from the server to the client to show the given documents in a "peeked" editor.

This request is handled by the client to show the given documents in a "peeked" editor (i.e. inline with / inside the editor canvas).

It requires the experimental client capability `"sourcekit/workspace/peekDocuments"` to use.

> [!NOTE]
> This request was previously named `workspace/peekDocuments`. The old name is still accepted for backward compatibility.

- params: `PeekDocumentsParams`
- result: `PeekDocumentsResult`

```ts
export interface PeekDocumentsParams {
  /**
   * The `DocumentUri` of the text document in which to show the "peeked" editor
   */
  uri: DocumentUri;

  /**
   * The `Position` in the given text document in which to show the "peeked editor"
   */
  position: Position;

  /**
   * An array `DocumentUri` of the documents to appear inside the "peeked" editor
   */
  locations: DocumentUri[];
}

/**
 * Response to indicate the `success` of the `PeekDocumentsRequest`
 */
export interface PeekDocumentsResult {
  success: boolean;
}
```

## `sourcekit/workspace/members`

Request that returns the members of a type identified by its USR.

The members declared in the type and in its extensions are returned, sorted by location. Implicit members, i.e. members synthesized by the compiler or added by a macro expansion, are not included. Nested types are members, but their own members are not included. Like `sourcekit/workspace/references`, the request only queries the index and does not require the client to open a document.

SourceKit-LSP will advertise `sourcekit/workspace/members` in its experimental server capabilities if it supports it.

> [!IMPORTANT]
> This request is experimental and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.

- params: `WorkspaceMembersParams`
- result: `SourceKitSymbolMember[]`

```ts
export interface WorkspaceMembersParams {
  /** The type whose members to return. */
  symbol: SourceKitSymbolIdentifier;
}

export interface SourceKitSymbolMember {
  /** The member's name, e.g. `foo(x:)`. */
  name: string;

  kind: SymbolKind;

  /** The member's primary definition or declaration. */
  location: Location;

  /** Identifies the member for further queries. */
  symbol: SourceKitSymbolIdentifier;

  /** Tags for this member, e.g. whether it is a `static` or `class` member. Omitted if the member has no tags. */
  tags?: SourceKitSymbolTag[];
}

/**
 * A SourceKit-LSP-specific tag on a symbol.
 *
 * Clients must ignore tags they don't know.
 */
export namespace SourceKitSymbolTag {
  /**
   * A type member declared `static`, such as a Swift `static` member or a C++ static member.
   */
  export const static = "static"

  /**
   * A type member declared `class`, such as a Swift `class` member or an Objective-C class method.
   */
  export const class = "class"
}
```

## `sourcekit/workspace/playgrounds`

Request for returning the list of all #Playground macros in the workspace.

Primarily designed to allow editors to provide a list of available playgrounds in the project workspace and allow
jumping to the locations where the #Playground macro was expanded.

The request fetches the list of all macros found in the workspace, returning the location, identifier, and optional label
when available for each #Playground macro expansion. If you want to keep the list of playgrounds up to date without needing to
call `sourcekit/workspace/playgrounds` each time a document is changed, you can filter for `swift.play` CodeLens returned by the `textDocument/codeLens` request.

SourceKit-LSP will advertise `sourcekit/workspace/playgrounds` in its experimental server capabilities if it supports it.

> [!NOTE]
> This request was previously named `workspace/playgrounds`. The old name is still accepted for backward compatibility.

- params: `WorkspacePlaygroundParams`
- result: `Playground[]`

```ts
export interface WorkspacePlaygroundParams {}

/**
 * A `Playground` represents a usage of the #Playground macro, providing the editor with the
 * location of the playground and identifiers to allow executing the playground through a "swift play" command.
 */
export interface Playground {
  /**
   * Unique identifier for the `Playground`. Client can run the playground by executing `swift play <id>`.
   *
   * This property is always present whether the `Playground` has a `label` or not.
   *
   * Follows the format output by `swift play --list`.
   */
  id: string;

  /**
   * The label that can be used as a display name for the playground. This optional property is only available
   * for named playgrounds. For example: `#Playground("hello") { print("Hello!) }` would have a `label` of `"hello"`.
   */
  label?: string

  /**
   * The location of where the #Playground macro was used in the source code.
   */
  location: Location
}
```

## `sourcekit/workspace/references`

Request that returns all references to a symbol identified by its USR.

Unlike `textDocument/references`, the symbol is not looked up from a source position, so the request does not require the client to open a document. The USR can be obtained from `textDocument/symbolInfo` or from the `data` of a call or type hierarchy item (see `SourceKitSymbolIdentifier`). Only indexed occurrences are returned; references to local symbols, which are not indexed, require `textDocument/references`.

SourceKit-LSP will advertise `sourcekit/workspace/references` in its experimental server capabilities if it supports it.

> [!IMPORTANT]
> This request is experimental and may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.

- params: `WorkspaceReferenceParams`
- result: `Location[]`

```ts
export interface WorkspaceReferenceParams {
  /** The symbol to find references to. */
  symbol: SourceKitSymbolIdentifier;

  /** Whether to include the declaration and definition of the symbol. Defaults to `false`. */
  includeDeclaration?: boolean;
}
```

## `sourcekit/workspace/synchronize`

Request from the client to the server to wait for SourceKit-LSP to handle all ongoing requests and, optionally, wait for background activity to finish.

> [!NOTE]
> This request was previously named `workspace/synchronize`. The old name is still accepted for backward compatibility.

This method is intended to be used in automated environments which need to wait for background activity to finish before executing requests that rely on that background activity to finish. Examples of such cases are:
 - Automated tests that need to wait for background indexing to finish and then checking the result of request results
 - Automated tests that need to wait for requests like file changes to be handled and checking behavior after those have been processed
 - Code analysis tools that want to use SourceKit-LSP to gather information about the project but can only do so after the index has been loaded

Because this request waits for all other SourceKit-LSP requests to finish, it limits parallel request handling and is ill-suited for any kind of interactive environment. In those environments, it is preferable to quickly give the user a result based on the data that is available and (let the user) re-perform the action if the underlying index data has changed.

- params: `SynchronizeParams`
- result: `void`

```ts
export interface SynchronizeParams {
  /**
   * Wait for the build server to have an up-to-date build graph by sending a `workspace/waitForBuildSystemUpdates` to
   * it.
   *
   * This is implied by `index = true`.
   *
   * This option is experimental, guarded behind the `synchronize-for-build-system-updates` experimental feature, and
   * may be modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.
   */
  buildServerUpdates?: bool;

  /**
   *  Wait for the build server to update its internal mapping of copied files to their original location.
   *
   * This option is experimental, guarded behind the `synchronize-copy-file-map` experimental feature, and may be
   * modified or removed in future versions of SourceKit-LSP without notice. Do not rely on it.
   */
  copyFileMap?: bool;

  /**
   * Wait for background indexing to finish and all index unit files to be loaded into indexstore-db.
   */
  index?: bool;
}
```

## `sourcekit/workspace/tests`

Request that returns symbols for all the test classes and test methods within the current workspace.

> [!NOTE]
> This request was previously named `workspace/tests`. The old name is still accepted for backward compatibility.

- params: `WorkspaceTestsParams`
- result: `TestItem[]`

```ts
export interface WorkspaceTestsParams {}
```

## `sourcekit/workspace/triggerReindex`

Request to re-index all files open in the SourceKit-LSP server.

Users should not need to rely on this request. The index should always be updated automatically in the background. Having to invoke this request means there is a bug in SourceKit-LSP's automatic re-indexing. It does, however, offer a workaround to re-index files when such a bug occurs where otherwise there would be no workaround.

> [!NOTE]
> This request was previously named `workspace/triggerReindex`. The old name is still accepted for backward compatibility.


- params: `TriggerReindexParams`
- result: `void`

```ts
export interface TriggerReindexParams {}
```

## Languages

Added a language with the identifier `tutorial` to support the `*.tutorial` files that
Swift DocC uses to define tutorials and tutorial overviews in its documentation catalogs.
It is expected that editors send document events for `tutorial` and `markdown` files if
they wish to request information about these files from SourceKit-LSP.
