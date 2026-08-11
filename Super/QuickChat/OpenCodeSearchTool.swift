import Darwin
import Foundation

enum OpenCodeSearchTool {
    static let searchID = "super_web_search"
    static let readPagesID = "super_web_read_pages"
    static let allowedIDs = Set([searchID, readPagesID])

    static func install(in runtimeDirectory: URL, apiKey: String) throws -> URL {
        let toolDirectory = runtimeDirectory
            .appendingPathComponent("config/opencode/tool", isDirectory: true)
        try FileManager.default.createDirectory(
            at: toolDirectory,
            withIntermediateDirectories: true
        )

        let toolURL = toolDirectory.appendingPathComponent("super_web.js")
        try source.write(to: toolURL, atomically: true, encoding: .utf8)

        let keyURL = runtimeDirectory.appendingPathComponent("firecrawl-api-key")
        try updateAPIKey(apiKey, at: keyURL)
        return keyURL
    }

    static func updateAPIKey(_ apiKey: String, at keyURL: URL) throws {
        let temporaryURL = keyURL
            .deletingLastPathComponent()
            .appendingPathComponent(".firecrawl-api-key-\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: temporaryURL.path,
            contents: Data(apiKey.utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard rename(temporaryURL.path, keyURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static let source = #"""
    import { readFile } from "node:fs/promises"

    const SEARCH_ENDPOINT = "https://api.firecrawl.dev/v2/search"
    const SCRAPE_ENDPOINT = "https://api.firecrawl.dev/v2/scrape"
    const MAX_RESPONSE_BYTES = 5_000_000
    const MAX_REQUESTS_PER_SESSION = 12
    const requestCounts = new Map()

    function consumeBudget(context, count) {
      const id = context?.sessionID || context?.messageID || "unknown"
      const used = requestCounts.get(id) || 0
      if (used + count > MAX_REQUESTS_PER_SESSION) {
        throw new Error(`Super's ${MAX_REQUESTS_PER_SESSION}-request web limit was reached for this response.`)
      }
      requestCounts.delete(id)
      requestCounts.set(id, used + count)
      if (requestCounts.size > 256) requestCounts.delete(requestCounts.keys().next().value)
    }

    async function apiKey() {
      const path = process.env.SUPER_FIRECRAWL_KEY_PATH
      if (!path) throw new Error("Super did not configure the Firecrawl credential path.")
      const key = (await readFile(path, "utf8")).trim()
      if (!key) throw new Error("Add your Firecrawl API key in Super Settings > Quick Chat.")
      return key
    }

    async function post(endpoint, body, context) {
      const signals = [AbortSignal.timeout(45_000)]
      if (context?.abort) signals.push(context.abort)
      const response = await fetch(endpoint, {
        method: "POST",
        signal: AbortSignal.any(signals),
        headers: {
          Authorization: `Bearer ${await apiKey()}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify(body),
      })
      const declaredLength = Number(response.headers.get("content-length"))
      if (Number.isFinite(declaredLength) && declaredLength > MAX_RESPONSE_BYTES) {
        await response.body?.cancel()
        throw new Error("Firecrawl returned too much content.")
      }
      const reader = response.body?.getReader()
      const chunks = []
      let length = 0
      if (reader) {
        while (true) {
          const { done, value } = await reader.read()
          if (done) break
          length += value.byteLength
          if (length > MAX_RESPONSE_BYTES) {
            await reader.cancel()
            throw new Error("Firecrawl returned too much content.")
          }
          chunks.push(value)
        }
      }
      const bytes = new Uint8Array(length)
      let offset = 0
      for (const chunk of chunks) {
        bytes.set(chunk, offset)
        offset += chunk.byteLength
      }
      const text = new TextDecoder().decode(bytes)
      if (!response.ok) {
        if (response.status === 401 || response.status === 403) {
          throw new Error("Firecrawl rejected the API key.")
        }
        if (response.status === 429) throw new Error("Firecrawl's rate limit was reached.")
        throw new Error(`Firecrawl HTTP ${response.status}: ${text.slice(0, 2048)}`)
      }
      try {
        return JSON.parse(text)
      } catch {
        throw new Error("Firecrawl returned malformed JSON.")
      }
    }

    function clip(value, limit) {
      return value.length <= limit ? value : `${value.slice(0, limit)}\n[Content truncated by Super]`
    }

    function validURL(value) {
      if (typeof value !== "string" || value.length > 4096) return undefined
      try {
        const url = new URL(value)
        return url.protocol === "http:" || url.protocol === "https:" ? url.toString() : undefined
      } catch {
        return undefined
      }
    }

    export const search = {
      description: "Search the live public web with Firecrawl when current or externally verifiable information would improve the answer.",
      args: {
        query: {
          type: "string",
          maxLength: 500,
          description: "A concise, self-contained web search query.",
        },
      },
      async execute(args, context) {
        const query = String(args.query ?? "").trim()
        if (!query) throw new Error("A non-empty search query is required.")
        if (query.length > 500) throw new Error("Search queries must be 500 characters or fewer.")
        consumeBudget(context, 1)
        const response = await post(SEARCH_ENDPOINT, {
          query,
          limit: 5,
          sources: ["web"],
        }, context)
        const results = Array.isArray(response?.data?.web) ? response.data.web : []
        const sources = results.flatMap((result) => {
          const url = validURL(result?.url)
          return url ? [{ url, title: typeof result.title === "string" ? result.title : undefined }] : []
        })
        const output = results.length
          ? results.map((result, index) => [
              `${index + 1}. ${result.title || result.url}`,
              `URL: ${result.url}`,
              result.description ? `Summary: ${result.description}` : undefined,
            ].filter(Boolean).join("\n")).join("\n\n")
          : "No results found."
        return {
          title: `Search: ${query}`,
          output: clip(output, 12000),
          metadata: { sources },
        }
      },
    }

    export const read_pages = {
      description: "Read focused content from up to four public HTTP(S) URLs with Firecrawl after search excerpts are insufficient.",
      args: {
        urls: {
          type: "array",
          items: { type: "string", maxLength: 4096 },
          minItems: 1,
          maxItems: 4,
          description: "One to four public HTTP(S) URLs to read.",
        },
        objective: {
          type: "string",
          maxLength: 500,
          description: "What information to extract from these pages.",
        },
      },
      async execute(args, context) {
        const urls = [...new Set((Array.isArray(args.urls) ? args.urls : [])
          .map((value) => validURL(String(value)))
          .filter(Boolean))].slice(0, 4)
        if (!urls.length) throw new Error("At least one valid public HTTP(S) URL is required.")
        const objective = String(args.objective ?? "").trim()
        if (objective.length > 500) throw new Error("Page-reading objectives must be 500 characters or fewer.")
        consumeBudget(context, urls.length)
        const pages = await Promise.all(urls.map(async (url) => {
          try {
            const response = await post(SCRAPE_ENDPOINT, {
              url,
              formats: ["markdown"],
              onlyMainContent: true,
              removeBase64Images: true,
            }, context)
            return { url, data: response?.data }
          } catch (error) {
            return { url, error: error instanceof Error ? error.message : String(error) }
          }
        }))
        if (!pages.some((page) => page.data)) {
          throw new Error(pages[0]?.error || "Firecrawl could not read the requested pages.")
        }
        const perPageLimit = Math.max(1000, Math.floor(16000 / pages.length))
        const sources = []
        const output = pages.map((page) => {
          if (!page.data) return `URL: ${page.url}\nError: ${page.error}`
          const metadata = page.data.metadata || {}
          const sourceURL = validURL(metadata.sourceURL || metadata.url || page.url) || page.url
          const title = typeof metadata.title === "string" ? metadata.title : sourceURL
          sources.push({ url: sourceURL, title })
          const markdown = typeof page.data.markdown === "string" && page.data.markdown.trim()
            ? page.data.markdown.trim()
            : "No readable page content."
          return `Title: ${title}\nURL: ${sourceURL}\n${clip(markdown, perPageLimit)}`
        }).join("\n\n")
        return {
          title: `Read ${sources.length} web page${sources.length === 1 ? "" : "s"}`,
          output: clip(`Objective: ${objective}\n\n${output}`, 16000),
          metadata: { sources },
        }
      },
    }
    """#
}
