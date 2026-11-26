import { AppStorageV2 } from '@kit.ArkUI'
import { AiSettings, useAiSettings } from '../model/AiSettings'
import { ChatMessage, ChatRole, MessageStatus } from '../model/ChatMessage'
import { Conversation, DEFAULT_CONVERSATION_TITLE } from '../model/Conversation'
import { ConversationStore, persistConversations, useConversationStore } from '../model/ConversationStore'
import { ModelProfile } from '../model/ModelProfile'
import { DEFAULT_SYSTEM_PROMPT, PromptSettings, usePromptSettings } from '../model/PromptSettings'
import { ChatApiMessage, ChatCompleteOptions, ChatService, ChatStreamOptions } from '../service/ChatService'
import { buildEarlyAnchor, RecentSelection, selectRecentHistory } from '../service/ContextPolicy'
import { MemorySnippet, SimpleVectorStore } from '../service/SimpleVectorStore'
import { generateSummary, selectSummaryChunk, SUMMARY_MIN_CHARS, SUMMARY_MIN_MESSAGES } from '../service/SummaryService'

/** 上下文消息的条数上限（单个模型设置里还能再调小/调大，这里只是全局兜底） */
const MAX_CONTEXT_MESSAGES = 200
/** 上下文字符预算的全局硬上限 */
const MAX_CONTEXT_CHARS_LIMIT = 200000
/** 无摘要时注入会话开头的锚点消息条数/字符上限 */
const EARLY_ANCHOR_MESSAGES = 6
const EARLY_ANCHOR_MAX_CHARS = 2000
/** 向量记忆：当前会话/跨会话片段数、跨会话最低分、总字符上限 */
const MEMORY_TOP_K_CURRENT = 4
const MEMORY_TOP_K_CROSS = 2
const MEMORY_CROSS_MIN_SCORE = 0.2
const MEMORY_MAX_CHARS = 3000
/** 单条扩展片段里每条消息最多保留的字符数 */
const MEMORY_MESSAGE_MAX_CHARS = 800
const MEMORY_QUERY_MAX_CHARS = 1500
const MEMORY_SEARCH_LIMIT = 20
/** 摘要：每次回复最多处理 1 个 chunk，会话激活预热最多 2 个 */
const SUMMARY_REPLY_CHUNKS = 1
const SUMMARY_WARMUP_CHUNKS = 2
/** 生成选项时带上的最近消息条数 */
const SUGGESTION_HISTORY = 12
/** 生成「3 条玩家候选发言」的系统指令（不注入角色扮演提示词，避免模型顺着 AI 角色说话） */
const SUGGESTION_SYSTEM_PROMPT = '你是一个「玩家发言候选生成器」。你的唯一任务是从玩家（用户）的第一人称视角，生成玩家接下来可能说的话。' +
  '严禁扮演或生成任何角色（AI）的台词、旁白、动作描写或剧情续写，也不要以 AI 身份回复。' +
  '只输出 3 行候选发言，每行一条；每条不超过 20 个字；不要编号、不要引号、不要解释、不要带「玩家：」等前缀。'

/** 去掉选项行首的角色前缀（玩家发言可用） */
function stripSpeakerLabel(line: string): string {
  const labels: string[] = ['玩家：', '玩家:', '用户：', '用户:', '我：', '我:', '玩家 ', '用户 ']
  for (const label of labels) {
    if (line.startsWith(label)) {
      return line.substring(label.length).trim()
    }
  }
  return line
}

/** 判断这行是不是 AI/角色台词（生成结果应只包含玩家发言） */
function isAssistantLine(line: string): boolean {
  const prefixes: string[] = ['角色：', '角色:', 'AI：', 'AI:', 'ai：', 'ai:', '旁白：', '旁白:']
  for (const prefix of prefixes) {
    if (line.startsWith(prefix)) {
      return true
    }
  }
  return false
}

/** 去掉选项行前面的序号、项目符号、引号 */
function stripOptionPrefix(line: string): string {
  let text = line.trim()
  while (text.length > 0) {
    const ch = text.charAt(0)
    if (ch === ' ' || ch === '-' || ch === '*' || ch === '•' || ch === '·' || ch === '、' ||
      ch === '.' || ch === ')' || ch === '）' || ch === '「' || ch === '"' || ch === '“') {
      text = text.substring(1)
    } else if (ch >= '0' && ch <= '9') {
      text = text.substring(1)
    } else {
      break
    }
  }
  return text.trim()
}

/** 把模型返回的多行文本解析成最多 3 条玩家候选发言 */
function parseOptionLines(text: string): string[] {
  const result: string[] = []
  const lines = text.split('\n')
  for (const raw of lines) {
    let line = stripOptionPrefix(raw)
    if (line.length === 0) {
      continue
    }
    // 过滤掉模型误生成的 AI/角色台词
    if (isAssistantLine(line)) {
      continue
    }
    line = stripSpeakerLabel(line)
    line = stripOptionPrefix(line)
    if (line.length === 0) {
      continue
    }
    if (line.length > 40) {
      line = `${line.substring(0, 40)}…`
    }
    result.push(line)
    if (result.length >= 3) {
      break
    }
  }
  return result
}

/**
 * 聊天页面的全局状态（多会话）。
 *
 * - conversations：会话列表（按最近更新时间排序）
 * - messages：当前会话的消息列表（流式内容通过 @Trace 驱动气泡刷新）
 * - isSending：是否正在等待/接收 AI 回复
 * - tick：内容版本号，用来触发消息列表滚动
 */
@ObservedV2
export class ChatStore {
  @Trace isSending: boolean = false
  @Trace tick: number = 0
  @Trace lastError: string = ''
  /** 自动生成的 3 条用户选项 */
  @Trace suggestedOptions: string[] = []
  @Trace optionsLoading: boolean = false

  private service: ChatService = new ChatService()
  private settings: AiSettings = useAiSettings()
  private promptSettings: PromptSettings = usePromptSettings()
  private conversationStore: ConversationStore = useConversationStore()
  /** 请求序号：新请求/停止都会自增，旧请求的异步收尾不能污染新状态 */
  private requestSeq: number = 0
  /** 选项生成序号，避免旧请求覆盖新选项 */
  private suggestionSeq: number = 0
  /** 简单的本地向量库，用于检索历史记忆 */
  private memoryStore: SimpleVectorStore = new SimpleVectorStore()

  // ---------------- 会话查询 ----------------

  get conversations(): Conversation[] {
    return this.conversationStore.sorted
  }

  get activeId(): string {
    return this.conversationStore.activeId
  }

  get activeConversation(): Conversation | null {
    return this.conversationStore.active
  }

  get messages(): ChatMessage[] {
    const conversation = this.conversationStore.active
    return conversation !== null ? conversation.messages : []
  }

  /** 按 id 取会话（长按菜单/复制用） */
  getConversation(id: string): Conversation | null {
    return this.conversationStore.find(id)
  }

  get hasMessages(): boolean {
    return this.messages.length > 0
  }

  /** 当前选中的模型是否可用 */
  get configReady(): boolean {
    const profile = this.settings.active
    return profile !== null && profile.isReady
  }

  /** 清空自动生成的选项（发送、切换、停止等场景） */
  clearSuggestions(): void {
    this.suggestionSeq += 1
    const hadOptions = this.suggestedOptions.length > 0 || this.optionsLoading
    this.suggestedOptions = []
    this.optionsLoading = false
    if (hadOptions) {
      this.tick += 1
    }
  }

  // ---------------- 会话操作 ----------------

  /**
   * 新建会话并选中
   */
  newChat(): void {
    if (this.isSending) {
      this.stop()
    }
    this.clearSuggestions()
    // 当前已经是空对话时直接复用，避免堆积一堆空会话
    const current = this.conversationStore.active
    if (current !== null && current.messages.length === 0) {
      this.tick += 1
      return
    }
    this.conversationStore.create(DEFAULT_CONVERSATION_TITLE)
    this.lastError = ''
    persistConversations(this.conversationStore)
    this.tick += 1
  }

  /**
   * 切换会话（切换前停止当前回复）
   */
  switchTo(id: string): void {
    if (this.conversationStore.activeId === id) {
      return
    }
    this.clearSuggestions()
    if (this.isSending) {
      this.stop()
    }
    if (this.conversationStore.switchTo(id)) {
      this.tick += 1
      persistConversations(this.conversationStore)
      const active = this.conversationStore.active
      if (active !== null) {
        this.maybeUpdateSummary(active, SUMMARY_WARMUP_CHUNKS)
      }
    }
  }

  /**
   * 删除会话，返回是否删除成功（至少保留一个会话）
   */
  deleteConversation(id: string): boolean {
    if (id === this.conversationStore.activeId && this.isSending) {
      this.stop()
    }
    const removed = this.conversationStore.remove(id)
    if (removed) {
      persistConversations(this.conversationStore)
      this.tick += 1
    }
    return removed
  }

  /**
   * 批量删除会话（多选删除）。全部删完时会自动新建一个空会话。
   */
  deleteConversations(ids: string[]): number {
    if (ids.length === 0) {
      return 0
    }
    this.clearSuggestions()
    if (this.isSending && ids.indexOf(this.conversationStore.activeId) >= 0) {
      this.stop()
    }
    const removed = this.conversationStore.removeMany(ids)
    if (removed > 0) {
      if (this.conversationStore.conversations.length === 0) {
        this.conversationStore.create(DEFAULT_CONVERSATION_TITLE)
      }
      persistConversations(this.conversationStore)
      this.tick += 1
    }
    return removed
  }

  /**
   * 删除某条用户消息及其之后的所有消息（消息菜单的「删除」）。
   */
  deleteMessage(conversationId: string, messageId: string): boolean {
    const conversation = this.conversationStore.find(conversationId)
    if (conversation === null) {
      return false
    }
    let index = -1
    for (let i = conversation.messages.length - 1; i >= 0; i--) {
      if (conversation.messages[i].id === messageId) {
        index = i
        break
      }
    }
    if (index < 0) {
      return false
    }
    this.invalidateSummary(conversation, index)
    this.clearSuggestions()
    if (this.isSending && this.conversationStore.activeId === conversationId) {
      this.stop()
    }
    const kept = conversation.messages.slice(0, index)
    conversation.messages = kept
    conversation.updatedAt = Date.now()
    if (kept.length === 0) {
      conversation.title = DEFAULT_CONVERSATION_TITLE
    }
    persistConversations(this.conversationStore)
    this.tick += 1
    return true
  }

  /**
   * 修改某会话最后一条用户消息，并重新生成这一轮回复。
   * 该用户消息之后的所有消息都会被丢弃。
   */
  editLastUserMessage(conversationId: string, newContent: string): boolean {
    const content = newContent.trim()
    if (content.length === 0) {
      return false
    }
    this.clearSuggestions()
    if (this.isSending) {
      this.stop()
    }
    const conversation = this.conversationStore.find(conversationId)
    if (conversation === null) {
      return false
    }
    let userIndex = -1
    for (let i = conversation.messages.length - 1; i >= 0; i--) {
      if (conversation.messages[i].role === ChatRole.USER) {
        userIndex = i
        break
      }
    }
    if (userIndex < 0) {
      return false
    }
    this.invalidateSummary(conversation, userIndex)
    const kept = conversation.messages.slice(0, userIndex)
    const newMessage = new ChatMessage(ChatRole.USER, content)
    kept.push(newMessage)
    conversation.messages = kept
    conversation.updatedAt = Date.now()
    if (conversation.title === DEFAULT_CONVERSATION_TITLE || conversation.title.trim().length === 0) {
      conversation.title = this.makeTitle(content)
    }
    if (this.conversationStore.activeId !== conversation.id) {
      this.conversationStore.switchTo(conversation.id)
    }
    persistConversations(this.conversationStore)
    this.tick += 1
    this.requestCompletion(conversation)
    return true
  }

  // ---------------- 消息操作 ----------------

  /**
   * 发送一条用户消息，并流式获取 AI 回复。
   */
  sendText(text: string): void {
    const content = text.trim()
    if (content.length === 0 || this.isSending) {
      return
    }
    this.clearSuggestions()
    const conversation = this.ensureConversation()
    const userMessage = new ChatMessage(ChatRole.USER, content)
    conversation.addMessage(userMessage)
    if (conversation.title === DEFAULT_CONVERSATION_TITLE || conversation.title.trim().length === 0) {
      conversation.title = this.makeTitle(content)
    }
    persistConversations(this.conversationStore)
    this.tick += 1
    this.requestCompletion(conversation)
  }

  /**
   * 停止当前回复，保留已经生成的内容。
   */
  stop(): void {
    if (!this.isSending) {
      return
    }
    this.clearSuggestions()
    this.requestSeq += 1
    this.service.cancel()
    const conversation = this.conversationStore.active
    if (conversation !== null) {
      const last = this.lastAssistantMessage(conversation)
      if (last !== null && last.status === MessageStatus.STREAMING) {
        last.status = MessageStatus.STOPPED
        if (last.content.trim().length === 0) {
          last.error = '已停止生成'
        }
      }
      conversation.updatedAt = Date.now()
    }
    this.isSending = false
    persistConversations(this.conversationStore)
    this.tick += 1
  }

  /**
   * 重新生成最后一条回复。
   */
  retry(): void {
    if (this.isSending) {
      return
    }
    this.clearSuggestions()
    const conversation = this.conversationStore.active
    if (conversation === null) {
      return
    }
    const kept = conversation.messages.slice()
    while (kept.length > 0 && kept[kept.length - 1].role === ChatRole.ASSISTANT) {
      kept.pop()
    }
    if (kept.length === 0) {
      return
    }
    this.invalidateSummary(conversation, kept.length)
    conversation.messages = kept
    conversation.updatedAt = Date.now()
    persistConversations(this.conversationStore)
    this.requestCompletion(conversation)
  }

  // ---------------- 内部实现 ----------------

  private ensureConversation(): Conversation {
    const conversation = this.conversationStore.active
    if (conversation !== null) {
      return conversation
    }
    return this.conversationStore.create(DEFAULT_CONVERSATION_TITLE)
  }

  private makeTitle(content: string): string {
    const oneLine = content.split('\n').join(' ').trim()
    return oneLine.length > 18 ? `${oneLine.substring(0, 18)}…` : oneLine
  }

  private lastAssistantMessage(conversation: Conversation): ChatMessage | null {
    for (let i = conversation.messages.length - 1; i >= 0; i--) {
      if (conversation.messages[i].role === ChatRole.ASSISTANT) {
        return conversation.messages[i]
      }
    }
    return null
  }

  /** 系统提示词 = 通用提示词 + 当前系统提示词的自定义部分 */
  private systemPromptText(): string {
    const activePrompt = this.promptSettings.activeSystemPrompt
    const common = this.promptSettings.commonPrompt.trim()
    const custom = activePrompt !== null ? activePrompt.content.trim() : ''
    if (common.length > 0 && custom.length > 0) {
      return `${common}\n\n${custom}`
    }
    if (common.length > 0) {
      return common
    }
    if (custom.length > 0) {
      return custom
    }
    return DEFAULT_SYSTEM_PROMPT
  }

  /** 最近一条用户消息，用来做向量检索的查询 */
  private latestUserContent(conversation: Conversation): string {
    for (let i = conversation.messages.length - 1; i >= 0; i--) {
      const message = conversation.messages[i]
      if (message.role === ChatRole.USER && message.content.trim().length > 0) {
        return message.content.trim()
      }
    }
    return ''
  }

  /** 最近一条有内容的 AI 回复 */
  private latestAssistantContent(conversation: Conversation): string {
    for (let i = conversation.messages.length - 1; i >= 0; i--) {
      const message = conversation.messages[i]
      if (message.role === ChatRole.ASSISTANT && message.content.trim().length > 0 &&
        message.status !== MessageStatus.ERROR && message.status !== MessageStatus.STREAMING) {
        return message.content.trim()
      }
    }
    return ''
  }

  /** 向量检索查询：最新用户消息 + 最新 AI 回复 + 会话标题 */
  private buildMemoryQuery(conversation: Conversation): string {
    const parts: string[] = []
    const user = this.latestUserContent(conversation)
    if (user.length > 0) {
      parts.push(user)
    }
    const assistant = this.latestAssistantContent(conversation)
    if (assistant.length > 0) {
      parts.push(assistant.length > 500 ? assistant.substring(0, 500) : assistant)
    }
    const title = conversation.title.trim()
    if (title.length > 0) {
      parts.push(title)
    }
    let query = parts.join('\n')
    if (query.length > MEMORY_QUERY_MAX_CHARS) {
      query = query.substring(0, MEMORY_QUERY_MAX_CHARS)
    }
    return query
  }

  /** 把向量命中的消息扩展成「一问一答」片段；跨会话时带上来源标题 */
  private expandMemorySnippet(hit: MemorySnippet, includedIds: string[],
    userLabel: string, assistantLabel: string, currentConversationId: string): string {
    const conversation = this.conversationStore.find(hit.conversationId)
    if (conversation === null) {
      return ''
    }
    let index = hit.messageIndex
    if (index < 0 || index >= conversation.messages.length ||
      conversation.messages[index].id !== hit.messageId) {
      index = -1
      for (let i = 0; i < conversation.messages.length; i++) {
        if (conversation.messages[i].id === hit.messageId) {
          index = i
          break
        }
      }
    }
    if (index < 0) {
      return ''
    }
    const target = conversation.messages[index]
    let start = index
    let end = index
    if (target.role === ChatRole.USER) {
      end = Math.min(index + 1, conversation.messages.length - 1)
    } else {
      start = Math.max(index - 1, 0)
    }
    const lines: string[] = []
    for (let i = start; i <= end; i++) {
      const message = conversation.messages[i]
      if (message.content.trim().length === 0) {
        continue
      }
      if (message.status === MessageStatus.ERROR || message.status === MessageStatus.STREAMING) {
        continue
      }
      if (includedIds.indexOf(message.id) >= 0) {
        continue
      }
      const speaker = message.role === ChatRole.USER ? userLabel : assistantLabel
      const text = message.content.trim()
      const shortened = text.length > MEMORY_MESSAGE_MAX_CHARS ?
        `${text.substring(0, MEMORY_MESSAGE_MAX_CHARS)}…` : text
      lines.push(`${speaker}：${shortened}`)
    }
    if (lines.length === 0) {
      return ''
    }
    const body = lines.join('\n')
    if (hit.conversationId === currentConversationId) {
      return body
    }
    return `来自「${hit.conversationTitle}」\n${body}`
  }

  /**
   * 用简单向量库检索与当前话题相关的历史片段。
   * includedIds 是已经放进最近上下文的消息，避免重复注入。
   */
  private buildMemoryMessage(conversation: Conversation, includedIds: string[],
    userLabel: string = '你', assistantLabel: string = 'AI'): string {
    const query = this.buildMemoryQuery(conversation)
    if (query.length < 2) {
      return ''
    }
    this.memoryStore.rebuild(this.conversationStore.conversations, conversation.id)
    const hits: MemorySnippet[] = this.memoryStore.search(query, MEMORY_SEARCH_LIMIT)
    const currentHits: MemorySnippet[] = []
    const crossHits: MemorySnippet[] = []
    for (const hit of hits) {
      if (includedIds.indexOf(hit.messageId) >= 0) {
        continue
      }
      if (hit.conversationId === conversation.id) {
        currentHits.push(hit)
      } else if (hit.score >= MEMORY_CROSS_MIN_SCORE) {
        crossHits.push(hit)
      }
    }
    const selected: MemorySnippet[] = []
    for (let i = 0; i < currentHits.length && i < MEMORY_TOP_K_CURRENT; i++) {
      selected.push(currentHits[i])
    }
    for (let i = 0; i < crossHits.length && i < MEMORY_TOP_K_CROSS; i++) {
      selected.push(crossHits[i])
    }

    const lines: string[] = []
    let usedChars = 0
    for (const hit of selected) {
      const snippet = this.expandMemorySnippet(hit, includedIds, userLabel, assistantLabel, conversation.id)
      if (snippet.length === 0) {
        continue
      }
      let text = snippet
      if (text.length > MEMORY_MAX_CHARS) {
        text = `${text.substring(0, MEMORY_MAX_CHARS)}…`
      }
      if (lines.length > 0 && usedChars + text.length > MEMORY_MAX_CHARS) {
        break
      }
      lines.push(text)
      usedChars += text.length
    }
    return lines.join('\n')
  }

  /**
   * 组装请求历史：系统提示词 + 前情摘要/开场锚点 + 向量记忆 + 最近窗口消息。
   */
  private buildHistory(conversation: Conversation, skipId: string): ChatApiMessage[] {
    const history: ChatApiMessage[] = []
    const profile = this.settings.active
    let maxCount = profile !== null ? profile.resolveContextMessages() : 40
    if (maxCount > MAX_CONTEXT_MESSAGES) {
      maxCount = MAX_CONTEXT_MESSAGES
    }
    let maxChars = profile !== null ? profile.resolveContextChars() : 48000
    if (maxChars > MAX_CONTEXT_CHARS_LIMIT) {
      maxChars = MAX_CONTEXT_CHARS_LIMIT
    }
    const recent: RecentSelection = selectRecentHistory(conversation.messages, skipId, maxCount, maxChars)

    let systemContent = this.systemPromptText()
    const summary = conversation.summary.trim()
    if (summary.length > 0) {
      systemContent = `${systemContent}\n\n【前情摘要】\n${summary}`
    } else if (conversation.messages.length > recent.messages.length) {
      // 还没摘要但已经丢弃了早期消息：先把会话开头（角色卡/设定）带进去
      const anchor = buildEarlyAnchor(conversation.messages, EARLY_ANCHOR_MESSAGES, EARLY_ANCHOR_MAX_CHARS)
      if (anchor.length > 0) {
        systemContent = `${systemContent}\n\n【开场与设定】\n${anchor}`
      }
    }

    const memoryText = this.buildMemoryMessage(conversation, recent.includedIds)
    if (memoryText.length > 0) {
      systemContent = `${systemContent}\n\n【相关历史记忆】\n${memoryText}`
    }

    const systemMessage: ChatApiMessage = { role: ChatRole.SYSTEM, content: systemContent }
    history.push(systemMessage)
    for (const item of recent.messages) {
      history.push(item)
    }
    console.info(`[context] msgs=${recent.messages.length} chars=${systemContent.length} ` +
      `summary=${summary.length} memory=${memoryText.length}`)
    return history
  }

  /** 编辑/删除早期消息后清空摘要（摘要覆盖区间被改动时） */
  private invalidateSummary(conversation: Conversation, changedIndex: number): void {
    if (conversation.summarizedCount > 0 && changedIndex < conversation.summarizedCount) {
      conversation.resetSummary()
    }
  }

  /** 未摘要前缀达到阈值时异步更新摘要 */
  private maybeUpdateSummary(conversation: Conversation, maxChunks: number): void {
    if (conversation.summaryBusy) {
      return
    }
    const profile = this.settings.active
    if (profile === null || !profile.isReady) {
      return
    }
    const recentWindow = profile.resolveContextMessages()
    const end = Math.max(0, conversation.messages.length - recentWindow)
    const pendingCount = end - conversation.summarizedCount
    if (pendingCount <= 0) {
      return
    }
    let pendingChars = 0
    for (let i = conversation.summarizedCount; i < end; i++) {
      pendingChars += conversation.messages[i].content.trim().length
    }
    if (pendingCount < SUMMARY_MIN_MESSAGES && pendingChars < SUMMARY_MIN_CHARS) {
      return
    }
    conversation.summaryBusy = true
    this.runSummary(conversation, maxChunks)
  }

  private async runSummary(conversation: Conversation, maxChunks: number): Promise<void> {
    let processed = 0
    try {
      while (processed < maxChunks) {
        const profile = this.settings.active
        if (profile === null || !profile.isReady) {
          return
        }
        const recentWindow = profile.resolveContextMessages()
        const end = Math.max(0, conversation.messages.length - recentWindow)
        if (end <= conversation.summarizedCount) {
          return
        }
        const chunk = selectSummaryChunk(conversation.messages, conversation.summarizedCount, end)
        if (chunk.messages.length === 0) {
          return
        }
        const baseCursor = conversation.summarizedCount
        const baseSummary = conversation.summary
        const baseVersion = conversation.summaryVersion
        const newSummary = await generateSummary(this.service, profile, baseSummary, chunk.messages)
        const still = this.conversationStore.find(conversation.id)
        if (still === null) {
          return
        }
        if (still.summaryVersion !== baseVersion || still.summarizedCount !== baseCursor ||
          still.summary !== baseSummary) {
          return
        }
        still.summary = newSummary
        still.summarizedCount = baseCursor + chunk.messages.length
        still.summaryUpdatedAt = Date.now()
        persistConversations(this.conversationStore)
        processed += 1
      }
    } catch (e) {
      const error = e as Error
      console.error(`[summary] 更新失败: ${error.message}`)
    } finally {
      conversation.summaryBusy = false
    }
  }

  /** 会话激活/应用启动时预热摘要（不阻塞 UI） */
  warmUpSummary(): void {
    const conversation = this.conversationStore.active
    if (conversation === null) {
      return
    }
    this.maybeUpdateSummary(conversation, SUMMARY_WARMUP_CHUNKS)
  }

  /** 组装「生成 3 条玩家候选发言」的请求消息（不注入角色设定，历史按玩家/角色标注） */
  private buildSuggestionMessages(conversation: Conversation): ChatApiMessage[] {
    const messages: ChatApiMessage[] = []
    let systemText = SUGGESTION_SYSTEM_PROMPT
    const summaryText = conversation.summary.trim()
    if (summaryText.length > 0) {
      systemText = `${systemText}\n\n【前情摘要】\n${summaryText}`
    }
    const systemMessage: ChatApiMessage = { role: ChatRole.SYSTEM, content: systemText }
    messages.push(systemMessage)

    const recent = conversation.messages.slice(-SUGGESTION_HISTORY)
    const recentIds: string[] = []
    const transcript: string[] = []
    for (const message of recent) {
      recentIds.push(message.id)
      if (message.content.trim().length === 0) {
        continue
      }
      if (message.status === MessageStatus.ERROR) {
        continue
      }
      const speaker = message.role === ChatRole.USER ? '玩家' : '角色'
      transcript.push(`【${speaker}】${message.content.trim()}`)
    }

    const lines: string[] = []
    const memoryText = this.buildMemoryMessage(conversation, recentIds, '玩家', '角色')
    if (memoryText.length > 0) {
      lines.push('【相关历史记忆】')
      lines.push(memoryText)
      lines.push('')
    }
    lines.push('以下是最近的对话记录（【玩家】= 用户，【角色】= AI）：')
    for (const entry of transcript) {
      lines.push(entry)
    }
    lines.push('')
    lines.push('请只从【玩家】的视角，输出玩家接下来可能说的 3 条候选发言。每行一条，不要编号、不要解释，不要生成【角色】的台词。')

    const userMessage: ChatApiMessage = { role: ChatRole.USER, content: lines.join('\n') }
    messages.push(userMessage)
    return messages
  }

  /** 请求 AI 生成 3 条与历史对话相关的用户选项 */
  private async generateSuggestions(conversation: Conversation): Promise<void> {
    if (!this.promptSettings.autoOptionsEnabled) {
      this.suggestedOptions = []
      return
    }
    if (conversation.id !== this.conversationStore.activeId) {
      return
    }
    const profile = this.settings.active
    if (profile === null || !profile.isReady) {
      return
    }
    const seq = ++this.suggestionSeq
    this.optionsLoading = true
    this.tick += 1
    try {
      const request: ChatCompleteOptions = {
        url: profile.resolveChatUrl(),
        apiKey: profile.apiKey,
        model: profile.model.trim().length > 0 ? profile.model.trim() : 'deepseek-chat',
        temperature: 0.7,
        maxTokens: 200,
        messages: this.buildSuggestionMessages(conversation)
      }
      const text = await this.service.complete(request)
      if (seq !== this.suggestionSeq) {
        return
      }
      this.suggestedOptions = parseOptionLines(text)
    } catch (e) {
      if (seq === this.suggestionSeq) {
        this.suggestedOptions = []
      }
    } finally {
      if (seq === this.suggestionSeq) {
        this.optionsLoading = false
        this.tick += 1
      }
    }
  }

  /**
   * 发起一次流式补全
   */
  private async requestCompletion(conversation: Conversation): Promise<void> {
    this.clearSuggestions()
    const seq = ++this.requestSeq
    const aiMessage = new ChatMessage(ChatRole.ASSISTANT, '')
    aiMessage.status = MessageStatus.STREAMING
    conversation.addMessage(aiMessage)
    this.isSending = true
    this.lastError = ''
    this.tick += 1
    persistConversations(this.conversationStore)

    const profile: ModelProfile | null = this.settings.active
    const options: ChatStreamOptions = {
      url: profile !== null ? profile.resolveChatUrl() : '',
      apiKey: profile !== null ? profile.apiKey : '',
      model: profile !== null && profile.model.trim().length > 0 ? profile.model.trim() : 'deepseek-chat',
      temperature: profile !== null ? profile.temperature : 0.7,
      maxTokens: profile !== null ? profile.resolveMaxTokens() : 0,
      messages: this.buildHistory(conversation, aiMessage.id),
      onDelta: (delta: string): void => {
        if (seq !== this.requestSeq) {
          return
        }
        aiMessage.content += delta
        this.tick += 1
      }
    }

    try {
      await this.service.stream(options)
      if (seq !== this.requestSeq) {
        return
      }
      if (aiMessage.status === MessageStatus.STREAMING) {
        if (aiMessage.content.trim().length > 0) {
          aiMessage.status = MessageStatus.DONE
          // 若当前提示词开启了「自动生成选项」，回复结束后生成 3 条候选项
          this.generateSuggestions(conversation)
          // 回复结束后异步滚动更新前情摘要
          this.maybeUpdateSummary(conversation, SUMMARY_REPLY_CHUNKS)
        } else {
          aiMessage.status = MessageStatus.ERROR
          aiMessage.error = 'AI 没有返回内容，请检查模型名称后重试'
        }
      }
    } catch (e) {
      if (seq !== this.requestSeq) {
        return
      }
      const error = e as Error
      aiMessage.status = MessageStatus.ERROR
      aiMessage.error = error.message !== undefined && error.message.length > 0 ? error.message : '请求失败，请重试'
      this.lastError = aiMessage.error
    } finally {
      if (seq === this.requestSeq) {
        this.isSending = false
      }
      conversation.updatedAt = Date.now()
      persistConversations(this.conversationStore)
      this.tick += 1
    }
  }
}

/** 全局唯一的聊天状态 */
export function useChat(): ChatStore {
  return AppStorageV2.connect(ChatStore, 'lzs_chat', () => new ChatStore())!
}
