import {
  InkKitEditor,
  InkKitError,
  canOpenLink,
  normalizeLinkAddress,
  type FindSession,
  type CapturedImage,
  type ClipboardOutput,
  type DocumentContext,
  type FormatCommand,
  type ImageAdapter,
  type ImageInsertion,
  type ImageImportContext,
  type PortableImage,
  type TextInputPreferences,
} from '@withmarfa/inkkit'
import '@withmarfa/inkkit/style.css'
import './style.css'
import { errorFields } from './diagnostics'

declare const __INKKIT_VERSION__: string
let diagnosticsEnabled = false
let diagnosticsEditor: InkKitEditor | undefined

function post(message: Record<string, unknown>): void {
  const host = (
    window as unknown as {
      webkit?: { messageHandlers?: { host?: { postMessage(message: unknown): void } } }
    }
  ).webkit?.messageHandlers?.host
  if (host) host.postMessage(message)
}

const root = document.getElementById('editor')
if (!root) throw new Error('editor root missing')
const retryableSnapshotCodes = new Set([
  'not-ready',
  'stale-document',
  'composition',
  'operation-pending',
  'preservation',
])
let generation = 0
let changeSequence = 0
const replies = new Map<
  string,
  { resolve(value: Record<string, string>): void; reject(error: Error): void }
>()
function imageRequest(
  action: string,
  context: DocumentContext,
  fields: Record<string, unknown>,
): Promise<Record<string, string>> {
  const requestId = crypto.randomUUID()
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => {
      replies.delete(requestId)
      reject(new Error('Image request timed out'))
    }, 15000)
    replies.set(requestId, {
      resolve(value) {
        clearTimeout(timeout)
        resolve(value)
      },
      reject(error) {
        clearTimeout(timeout)
        reject(error)
      },
    })
    post({
      type: 'imageRequest',
      action,
      requestId,
      documentId: context.documentId,
      generation: context.generation,
      ...fields,
    })
  })
}
function encode(bytes: Uint8Array): string {
  let binary = ''
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary)
}
function decode(value: string): Uint8Array {
  return Uint8Array.from(atob(value), (character) => character.charCodeAt(0))
}
const images: ImageAdapter = {
  presentation(reference) {
    return /^images\/[0-9a-f]{64}\.(?:png|jpg|gif|webp)$/.test(reference)
      ? { url: `memo-image://memo/${reference}` }
      : undefined
  },
  async importImage(input: CapturedImage, context: ImageImportContext) {
    const reply = await imageRequest('import', context, {
      bytesBase64: encode(input.bytes),
      mimeType: input.mimeType,
      filename: input.filename,
    })
    if (!reply.reference) throw new Error('Image import returned no reference')
    return { reference: reply.reference }
  },
  async exportImage(reference: string, context: DocumentContext): Promise<PortableImage> {
    const reply = await imageRequest('export', context, { reference })
    if (!reply.bytesBase64 || !reply.mimeType) throw new Error('Image bytes unavailable')
    return { bytes: decode(reply.bytesBase64), mimeType: reply.mimeType }
  },
  contextMenu(reference, point) {
    post({ type: 'imageMenu', reference, x: point.clientX, y: point.clientY })
  },
}
function writeClipboard(output: ClipboardOutput): Promise<void> {
  // InkKit describes degraded output in the output itself and no longer reports it as an error.
  if (output.images.some((slot) => slot.error))
    post({
      type: 'editorWarning',
      message: 'Some copied images were unavailable; their descriptions were retained',
    })
  if (output.diagrams.some((diagram) => diagram.error))
    post({
      type: 'editorWarning',
      message: 'Some copied diagrams were unavailable; their source was retained',
    })
  const requestId = crypto.randomUUID()
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => {
      replies.delete(requestId)
      reject(new Error('Clipboard write timed out'))
    }, 15000)
    replies.set(requestId, {
      resolve() {
        clearTimeout(timeout)
        resolve()
      },
      reject(error) {
        clearTimeout(timeout)
        reject(error)
      },
    })
    post({
      type: 'writeClipboard',
      requestId,
      documentId: output.documentId,
      generation: output.generation,
      text: output.text,
      html: output.html,
      images: output.images.flatMap((slot) =>
        slot.image
          ? [
              {
                bytesBase64: encode(slot.image.bytes),
                mimeType: slot.image.mimeType,
                alt: slot.alt,
              },
            ]
          : [],
      ),
    })
  })
}
/** The typing and display settings Memos offers. Everything else keeps InkKit's default. */
type Preferences = {
  pairBrackets: boolean
  continueLists: boolean
  foldHeadings: boolean
  plainTextPaste: boolean
}
const defaultPreferences: Preferences = {
  pairBrackets: false,
  continueLists: true,
  foldHeadings: false,
  plainTextPaste: false,
}
// InkKit replaces the whole set on each call, so the fixed choices travel with the settings.
function textInput(preferences: Preferences): TextInputPreferences {
  return {
    smartPunctuation: false,
    pairBrackets: preferences.pairBrackets,
    continueLists: preferences.continueLists,
    paste: preferences.plainTextPaste ? 'plainText' : 'formatted',
  }
}
const characterSegments = new Intl.Segmenter(undefined, { granularity: 'grapheme' })
const wordSegments = new Intl.Segmenter(undefined, { granularity: 'word' })
let countsEditor: InkKitEditor | undefined
let countsPending = false
let findBar: FindSession
let countedText: { text: string; documentId: string; generation: number } | undefined
function scheduleCounts(): void {
  if (countsPending) return
  countsPending = true
  queueMicrotask(() => {
    countsPending = false
    if (!countsEditor) return
    try {
      const snapshot = countsEditor.textSnapshot(generation)
      if (
        countedText?.text === snapshot.text &&
        countedText.documentId === snapshot.documentId &&
        countedText.generation === snapshot.generation
      )
        return
      countedText = snapshot
      post({
        type: 'textCounts',
        documentId: snapshot.documentId,
        generation: snapshot.generation,
        characters: Array.from(characterSegments.segment(snapshot.text)).length,
        words: Array.from(wordSegments.segment(snapshot.text)).filter((part) => part.isWordLike)
          .length,
      })
    } catch (error) {
      // Composition and pending imports do not replace a valid count with zero.
      if (!(error instanceof InkKitError) || !retryableSnapshotCodes.has(error.code)) throw error
    }
  })
}
const editor = await InkKitEditor.mount(
  root,
  {
    changed(snapshot) {
      scheduleCounts()
      post({
        type: 'changed',
        markdown: snapshot.text,
        generation: snapshot.generation,
        sequence: ++changeSequence,
      })
    },
    commandStateChanged(state) {
      scheduleCounts()
      post({ type: 'commandState', ...state })
    },
    openLink(href) {
      if (canOpenLink(href)) post({ type: 'openLink', href: href.trim() })
    },
    linkMenu(link, point) {
      if (link.kind !== 'web') return
      const href = link.href.trim()
      post({
        type: 'linkMenu',
        href,
        openable: link.openable && canOpenLink(href),
        x: point.clientX,
        y: point.clientY,
      })
    },
    copy(text) {
      post({ type: 'copy', text })
    },
    error(error) {
      post({
        type: 'editorWarning',
        ...errorFields(error, generation, diagnosticsEditor, diagnosticsEnabled),
      })
    },
    clipboard: writeClipboard,
  },
  {
    images,
    textInput: textInput(defaultPreferences),
    display: { foldHeadings: defaultPreferences.foldHeadings },
    slashMenu: { enabled: false },
  },
)
countsEditor = editor
diagnosticsEditor = editor
findBar = editor.findSession((state) =>
  post({
    type: 'searchState',
    documentId: state.documentId,
    generation: state.generation,
    query: state.query,
    current: state.current,
    total: state.total,
  }),
)
editor.setViewport({ scrollContainer: root, insets: { top: 24, bottom: 96 } })
function command<T>(operation: () => T): T | { commandError: string; message: string } {
  try {
    return operation()
  } catch (error) {
    // Expected command guards must not poison the native document through a global script error.
    if (error instanceof InkKitError)
      return {
        commandError: error.code,
        ...errorFields(error, generation, editor, diagnosticsEnabled),
      }
    throw error
  }
}
const facade = {
  setDiagnosticsEnabled(enabled: boolean) {
    diagnosticsEnabled = enabled
    editor.setDiagnosticsEnabled(enabled)
  },
  diagnosticReport() {
    return {
      ...editor.diagnosticReport(),
      editorVersion: __INKKIT_VERSION__,
    }
  },
  load(text: string, nextGeneration: number, documentId = String(nextGeneration)) {
    editor.loadDocument({ text, generation: nextGeneration, documentId, format: 'md' })
    generation = nextGeneration
    scheduleCounts()
  },
  reload(text: string, nextGeneration: number, documentId = String(nextGeneration)) {
    editor.reloadDocument({ text, generation: nextGeneration, documentId, format: 'md' })
    generation = nextGeneration
    scheduleCounts()
  },
  rebind(
    expectedGeneration: number,
    nextGeneration: number,
    expectedDocumentId: string,
    documentId: string,
  ) {
    if (generation !== expectedGeneration) throw new Error('The memo changed')
    let snapshot: ReturnType<InkKitEditor['snapshot']>
    try {
      snapshot = editor.snapshot(expectedGeneration)
    } catch (error) {
      if (!(error instanceof InkKitError) || !retryableSnapshotCodes.has(error.code)) throw error
      return {
        rejected: true,
        snapshotError: error.code,
        documentId: expectedDocumentId,
        ...errorFields(error, generation, editor, diagnosticsEnabled),
      }
    }
    if (snapshot.documentId !== expectedDocumentId) throw new Error('The memo changed')
    editor.reloadDocument({
      text: snapshot.text,
      generation: nextGeneration,
      documentId,
      format: 'md',
    })
    generation = nextGeneration
    scheduleCounts()
    return { ...snapshot, generation: nextGeneration, documentId }
  },
  refresh(
    expectedGeneration: number,
    nextGeneration: number,
    expectedDocumentId: string,
    documentId: string,
    expectedSource: string,
    text: string,
  ) {
    if (generation !== expectedGeneration) throw new Error('The memo changed')
    let snapshot: ReturnType<InkKitEditor['snapshot']>
    try {
      snapshot = editor.snapshot(expectedGeneration)
    } catch (error) {
      if (!(error instanceof InkKitError) || !retryableSnapshotCodes.has(error.code)) throw error
      return {
        rejected: true,
        snapshotError: error.code,
        documentId: expectedDocumentId,
        ...errorFields(error, generation, editor, diagnosticsEnabled),
      }
    }
    if (snapshot.documentId !== expectedDocumentId) throw new Error('The memo changed')
    if (snapshot.text !== expectedSource)
      return { ...snapshot, applied: false, sequence: changeSequence }
    editor.reloadDocument({ text, generation: nextGeneration, documentId, format: 'md' })
    generation = nextGeneration
    scheduleCounts()
    return { text, applied: true, generation: nextGeneration, documentId, sequence: changeSequence }
  },
  snapshot(expectedGeneration: number) {
    try {
      return editor.snapshot(expectedGeneration)
    } catch (error) {
      // An expected rejection must not reach WKWebView's global script-error listener.
      if (error instanceof InkKitError)
        return {
          snapshotError: error.code,
          ...errorFields(error, generation, editor, diagnosticsEnabled),
        }
      throw error
    }
  },
  viewport: () => editor.viewport(),
  clipboard: () => editor.clipboardSnapshot('document', generation),
  format: (name: FormatCommand, destination: string | null, expected: number) =>
    command(() => {
      if (name !== 'link' || !destination)
        return editor.format(name, destination ? { destination } : undefined, expected)
      const address = normalizeLinkAddress(destination)
      if (!address) throw new InkKitError('invalid-argument', 'The link address cannot be opened')
      return editor.format(name, { destination: address }, expected)
    }),
  moveBlock: (direction: 'up' | 'down', expected: number) =>
    command(() => editor.moveBlock(direction, expected)),
  focus: (expected: number) => command(() => editor.focus(expected)),
  // Native responder resignation does not clear WebKit's retained DOM text focus.
  blur: (expected: number) => command(() => editor.blur(expected)),
  find: (text: string, expected: number, direction = 0) =>
    command(() =>
      findBar.find(
        text,
        direction ? { direction: direction > 0 ? 'next' : 'previous' } : undefined,
        expected,
      ),
    ),
  setFindInset: (height: number, expected: number) =>
    command(() => {
      if (expected !== generation) throw new InkKitError('stale-document', 'The memo changed')
      if (!Number.isFinite(height) || height < 0)
        throw new InkKitError('invalid-argument', 'Find inset must be a nonnegative height')
      const top = Math.max(24, height + (height > 0 ? 8 : 0))
      root.style.setProperty('--inkkit-padding-top', `${top}px`)
      editor.setViewport({ scrollContainer: root, insets: { top, bottom: 96 } })
    }),
  replace: (search: string, replacement: string, expected: number) =>
    command(() => findBar.replace(search, replacement, expected)),
  replaceAll: (search: string, replacement: string, expected: number) =>
    command(() => findBar.replaceAll(search, replacement, expected)),
  setEditingMode: (mode: 'source' | 'formatted', expected: number) =>
    command(() => {
      editor.setEditingMode(mode, expected)
    }),
  undo: (expected: number) => command(() => editor.undo(expected)),
  redo: (expected: number) => command(() => editor.redo(expected)),
  async printable(expected: number) {
    try {
      const output = await editor.printableSnapshot(expected)
      return {
        documentId: output.documentId,
        generation: output.generation,
        revision: output.revision,
        html: output.html,
        warnings: output.warnings,
      }
    } catch (error) {
      if (error instanceof InkKitError)
        return {
          snapshotError: error.code,
          ...errorFields(error, generation, editor, diagnosticsEnabled),
        }
      throw error
    }
  },
  insertPaths: (paths: string[], x: number, y: number, expected: number) =>
    command(() => editor.insertPaths(paths, { clientX: x, clientY: y }, expected)),
  insertImages: (images: ImageInsertion[], x: number | null, y: number | null, expected: number) =>
    command(() =>
      editor.insertImages(
        images,
        x != null && y != null ? { clientX: x, clientY: y } : undefined,
        expected,
      ),
    ),
  pasteAsPlainText: (text: string, expected = generation) =>
    command(() => editor.pasteAsPlainText(text, expected)),
  table: (
    name: Parameters<InkKitEditor['table']>[0],
    options?: Parameters<InkKitEditor['table']>[1],
    expected = generation,
  ) => command(() => editor.table(name, options ?? undefined, expected)),
  pasteNative: (payload: {
    text: string
    html?: string
    generation: number
    images: { bytesBase64: string; mimeType: string; filename?: string; source?: string }[]
  }) => {
    void editor
      .paste(
        {
          text: payload.text,
          html: payload.html,
          images: payload.images.map((image) => ({
            bytes: decode(image.bytesBase64),
            mimeType: image.mimeType,
            filename: image.filename,
            source: image.source,
          })),
        },
        payload.generation,
      )
      .catch((error) =>
        post({
          type: 'editorWarning',
          ...errorFields(error, payload.generation, editor, diagnosticsEnabled),
        }),
      )
  },
  clipboardResponse(requestId: string, value: Record<string, string>) {
    const pending = replies.get(requestId)
    if (!pending) return
    replies.delete(requestId)
    if (value.error) pending.reject(new Error(value.error))
    else pending.resolve(value)
  },
  imageResponse(requestId: string, value: Record<string, string>) {
    const pending = replies.get(requestId)
    if (!pending) return
    replies.delete(requestId)
    if (value.error) pending.reject(new Error(value.error))
    else pending.resolve(value)
  },
  setAccent: (color: string) =>
    document.documentElement.style.setProperty('--inkkit-accent-color', color),
  setTextSize: (px: number) => document.documentElement.style.setProperty('font-size', `${px}px`),
  setKeymap: editor.setKeymap.bind(editor),
  setSlashMenuEnabled: editor.setSlashMenuEnabled.bind(editor),
  setPreferences(preferences: Preferences) {
    editor.setTextInputPreferences(textInput(preferences))
    editor.setDisplayPreferences({ foldHeadings: preferences.foldHeadings })
  },
}
Object.assign(window, { editor: facade })
window.addEventListener('error', () => post({ type: 'error', classification: 'script-error' }))
window.addEventListener('unhandledrejection', () =>
  post({ type: 'error', classification: 'unhandled-rejection' }),
)
post({ type: 'ready' })
