import Darwin
import Foundation

enum OpenCodeSearchTool {
    static let pluginID = "super.quick-chat"
    static let searchID = "super_web_search"
    static let readPagesID = "super_web_read_pages"
    static let allowedIDs = Set([searchID, readPagesID])

    struct Configuration: Codable {
        let provider: QuickChatSearchProvider
        let apiKey: String
        let parallelMode: QuickChatParallelSearchMode

        init(_ configuration: QuickChatSearchConfiguration?) {
            provider = configuration?.provider ?? .firecrawl
            apiKey = configuration?.apiKey ?? ""
            parallelMode = configuration?.parallelMode ?? .fast
        }
    }

    struct Installation {
        let pluginDirectory: URL
        let configurationURL: URL
    }

    /// Writes Super's OpenCode 2 plugin (web search, page reading and the
    /// clock) and the private search configuration it reads per request.
    static func install(
        in runtimeDirectory: URL,
        configuration: Configuration
    ) throws -> Installation {
        let pluginDirectory = runtimeDirectory
            .appendingPathComponent("plugins/super-quick-chat", isDirectory: true)
        try FileManager.default.createDirectory(
            at: pluginDirectory,
            withIntermediateDirectories: true
        )
        try pluginSource.write(
            to: pluginDirectory.appendingPathComponent("index.js"),
            atomically: true,
            encoding: .utf8
        )
        try source.write(
            to: pluginDirectory.appendingPathComponent("super_web.js"),
            atomically: true,
            encoding: .utf8
        )
        try QuickChatDateTimeTool.openCodeSource.write(
            to: pluginDirectory.appendingPathComponent("\(QuickChatDateTimeTool.name).js"),
            atomically: true,
            encoding: .utf8
        )

        let configurationURL = runtimeDirectory.appendingPathComponent("web-search-config.json")
        try updateConfiguration(configuration, at: configurationURL)
        return Installation(pluginDirectory: pluginDirectory, configurationURL: configurationURL)
    }

    static func updateConfiguration(
        _ configuration: Configuration,
        at configurationURL: URL
    ) throws {
        let temporaryURL = configurationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".web-search-config-\(UUID().uuidString)")
        let data = try JSONEncoder().encode(configuration)
        guard FileManager.default.createFile(
            atPath: temporaryURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard rename(temporaryURL.path, configurationURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Plugin tools are not gated by tool name, so each execution asserts its
    /// own permission action; Quick Chat's session rules deny everything
    /// except the tools enabled for that request. Code Mode is denied, so
    /// tools are listed directly.
    private static let pluginSource = #"""
    import dateTimeTool from "./get_date_time.js"
    import { readPagesTool, searchTool } from "./super_web.js"

    const tools = [searchTool, readPagesTool, dateTimeTool]

    export default {
      id: "super.quick-chat",
      async setup(ctx) {
        await ctx.tool.transform((editor) => {
          for (const tool of tools) {
            editor.add({
              name: tool.name,
              description: tool.description,
              input: tool.input,
              options: { codemode: false },
              async execute(input, context) {
                await ctx.permission.assert({
                  sessionID: context.sessionID,
                  agent: context.agent,
                  source: { type: "tool", messageID: context.messageID, id: context.id },
                  action: tool.name,
                  resources: ["*"],
                })
                return tool.execute(input, context)
              },
            })
          }
        })
      },
    }
    """#

    private static let source = #"""
    import { readFile } from "node:fs/promises"

    const FIRECRAWL_SEARCH_ENDPOINT = "https://api.firecrawl.dev/v2/search"
    const FIRECRAWL_SCRAPE_ENDPOINT = "https://api.firecrawl.dev/v2/scrape"
    const PARALLEL_SEARCH_ENDPOINT = "https://api.parallel.ai/v1/search"
    const PARALLEL_EXTRACT_ENDPOINT = "https://api.parallel.ai/v1/extract"
    const MAX_RESPONSE_BYTES = 5_000_000
    const MAX_REQUESTS_PER_SESSION = 12
    const PARALLEL_MODES = new Set(["turbo", "fast", "basic", "advanced"])
    const requestCounts = new Map()

    function contextID(context) {
      return context?.sessionID || context?.messageID || "unknown"
    }

    function parallelSessionID(context) {
      return `super-${contextID(context)}`.slice(0, 1000)
    }

    function retainBounded(map, key, value) {
      map.delete(key)
      map.set(key, value)
      if (map.size > 256) map.delete(map.keys().next().value)
    }

    function consumeBudget(context, count) {
      const id = contextID(context)
      const used = requestCounts.get(id) || 0
      if (used + count > MAX_REQUESTS_PER_SESSION) {
        throw new Error(`Super's ${MAX_REQUESTS_PER_SESSION}-request web limit was reached for this response.`)
      }
      retainBounded(requestCounts, id, used + count)
    }

    async function configuration() {
      const path = process.env.SUPER_WEB_SEARCH_CONFIG_PATH
      if (!path) throw new Error("Super did not configure the web search credential path.")
      let value
      try {
        value = JSON.parse(await readFile(path, "utf8"))
      } catch {
        throw new Error("Super's web search configuration could not be read.")
      }
      if (value?.provider !== "firecrawl" && value?.provider !== "parallel") {
        throw new Error("Super configured an unsupported web search provider.")
      }
      const apiKey = typeof value.apiKey === "string" ? value.apiKey.trim() : ""
      const providerName = value.provider === "parallel" ? "Parallel" : "Firecrawl"
      if (!apiKey) throw new Error(`Add your ${providerName} API key in Super Settings > Quick Chat.`)
      const parallelMode = PARALLEL_MODES.has(value.parallelMode) ? value.parallelMode : "fast"
      return { provider: value.provider, providerName, apiKey, parallelMode }
    }

    async function post(config, endpoint, body, context) {
      const signals = [AbortSignal.timeout(45_000)]
      if (context?.signal) signals.push(context.signal)
      const headers = { "Content-Type": "application/json" }
      if (config.provider === "parallel") headers["x-api-key"] = config.apiKey
      else headers.Authorization = `Bearer ${config.apiKey}`
      const response = await fetch(endpoint, {
        method: "POST",
        signal: AbortSignal.any(signals),
        headers,
        body: JSON.stringify(body),
      })
      const declaredLength = Number(response.headers.get("content-length"))
      if (Number.isFinite(declaredLength) && declaredLength > MAX_RESPONSE_BYTES) {
        await response.body?.cancel()
        throw new Error(`${config.providerName} returned too much content.`)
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
            throw new Error(`${config.providerName} returned too much content.`)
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
          throw new Error(`${config.providerName} rejected the API key.`)
        }
        if (response.status === 429) {
          throw new Error(`${config.providerName}'s rate limit was reached.`)
        }
        throw new Error(`${config.providerName} HTTP ${response.status}: ${text.slice(0, 2048)}`)
      }
      try {
        return JSON.parse(text)
      } catch {
        throw new Error(`${config.providerName} returned malformed JSON.`)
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

    function clean(value) {
      return typeof value === "string" && value.trim() ? value.trim() : undefined
    }

    function mergedSources(sources) {
      const byURL = new Map()
      for (const source of sources) {
        if (!byURL.has(source.url) || (!byURL.get(source.url).title && source.title)) {
          byURL.set(source.url, source)
        }
      }
      return [...byURL.values()]
    }

    export const searchTool = {
      name: "super_web_search",
      description: "Search the live public web with Super's configured search provider when current or externally verifiable information would improve the answer.",
      input: {
        type: "object",
        properties: {
          query: {
            type: "string",
            maxLength: 500,
            description: "A concise, self-contained web search query.",
          },
        },
        required: ["query"],
        additionalProperties: false,
      },
      async execute(args, context) {
        const query = String(args?.query ?? "").trim()
        if (!query) throw new Error("A non-empty search query is required.")
        if (query.length > 500) throw new Error("Search queries must be 500 characters or fewer.")
        const config = await configuration()
        consumeBudget(context, 1)

        let response
        let results
        if (config.provider === "parallel") {
          const body = {
            objective: query,
            search_queries: [query.slice(0, 200)],
            mode: config.parallelMode,
            max_chars_total: 12000,
            session_id: parallelSessionID(context),
          }
          response = await post(config, PARALLEL_SEARCH_ENDPOINT, body, context)
          results = Array.isArray(response?.results) ? response.results : []
        } else {
          response = await post(config, FIRECRAWL_SEARCH_ENDPOINT, {
            query,
            limit: 5,
            sources: ["web"],
          }, context)
          results = Array.isArray(response?.data?.web) ? response.data.web : []
        }

        const sources = mergedSources(results.flatMap((result) => {
          const url = validURL(result?.url)
          return url ? [{ url, title: clean(result.title) }] : []
        }))
        const output = results.length
          ? results.map((result, index) => {
              const excerpts = Array.isArray(result?.excerpts)
                ? result.excerpts.filter((value) => clean(value)).join("\n")
                : clean(result?.description)
              return [
                `${index + 1}. ${clean(result?.title) || result?.url}`,
                `URL: ${result?.url}`,
                clean(result?.publish_date) ? `Published: ${result.publish_date.trim()}` : undefined,
                excerpts ? `Summary: ${excerpts}` : undefined,
              ].filter(Boolean).join("\n")
            }).join("\n\n")
          : "No results found."
        return {
          content: clip(output, 12000),
          metadata: { sources },
        }
      },
    }

    export const readPagesTool = {
      name: "super_web_read_pages",
      description: "Read focused content from up to four public HTTP(S) URLs with Super's configured search provider after search excerpts are insufficient.",
      input: {
        type: "object",
        properties: {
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
        required: ["urls"],
        additionalProperties: false,
      },
      async execute(args, context) {
        const urls = [...new Set((Array.isArray(args?.urls) ? args.urls : [])
          .map((value) => validURL(String(value)))
          .filter(Boolean))].slice(0, 4)
        if (!urls.length) throw new Error("At least one valid public HTTP(S) URL is required.")
        const objective = String(args?.objective ?? "").trim()
        if (objective.length > 500) throw new Error("Page-reading objectives must be 500 characters or fewer.")
        const config = await configuration()
        consumeBudget(context, urls.length)

        let pages
        let errors = []
        if (config.provider === "parallel") {
          const body = {
            urls,
            max_chars_total: 16000,
            session_id: parallelSessionID(context),
          }
          if (objective) {
            body.objective = objective
          }
          const response = await post(config, PARALLEL_EXTRACT_ENDPOINT, body, context)
          pages = (Array.isArray(response?.results) ? response.results : []).map((page) => ({
            success: true,
            url: validURL(page?.url) || page?.url,
            title: clean(page?.title),
            content: clean(page?.full_content)
              || (Array.isArray(page?.excerpts) ? page.excerpts.filter((value) => clean(value)).join("\n") : undefined),
          }))
          errors = Array.isArray(response?.errors) ? response.errors : []
        } else {
          pages = await Promise.all(urls.map(async (url) => {
            try {
              const response = await post(config, FIRECRAWL_SCRAPE_ENDPOINT, {
                url,
                formats: ["markdown"],
                onlyMainContent: true,
                removeBase64Images: true,
              }, context)
              if (!response?.data) throw new Error("Firecrawl returned malformed page data.")
              const metadata = response?.data?.metadata || {}
              return {
                success: true,
                url: validURL(metadata.sourceURL || metadata.url || url) || url,
                title: clean(metadata.title),
                content: clean(response?.data?.markdown),
              }
            } catch (error) {
              return { url, error: error instanceof Error ? error.message : String(error) }
            }
          }))
        }
        if (!pages.some((page) => page?.success)) {
          const firstError = errors[0]
          const detail = typeof firstError === "string"
            ? firstError
            : clean(firstError?.content) || clean(firstError?.error)
              || clean(firstError?.message) || clean(firstError?.error_type)
          throw new Error(detail || pages[0]?.error || `${config.providerName} could not read the requested pages.`)
        }

        const perPageLimit = Math.max(1000, Math.floor(16000 / Math.max(pages.length, 1)))
        const sources = []
        const output = pages.map((page) => {
          if (page.error) return `URL: ${page.url}\nError: ${page.error}`
          const sourceURL = validURL(page.url)
          const title = page.title || sourceURL || page.url
          if (sourceURL) sources.push({ url: sourceURL, title: page.title })
          return `Title: ${title}\nURL: ${sourceURL || page.url}\n${clip(page.content || "No readable page content.", perPageLimit)}`
        })
        for (const error of errors) {
          const detail = typeof error === "string"
            ? error
            : [
                clean(error?.url),
                clean(error?.content) || clean(error?.error)
                  || clean(error?.message) || clean(error?.error_type),
              ].filter(Boolean).join(": ")
          if (detail) output.push(`Error: ${detail}`)
        }
        return {
          content: clip(`Objective: ${objective}\n\n${output.join("\n\n")}`, 16000),
          metadata: { sources: mergedSources(sources) },
        }
      },
    }
    """#
}
