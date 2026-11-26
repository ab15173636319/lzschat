import { ChatMessage } from './ChatMessage'

/** 新会话的默认标题 */
export const DEFAULT_CONVERSATION_TITLE = '新对话'

function twoDigits(value: number): string {
  return value < 10 ? `0${value}` : `${value}`
}

/**
 * 一个会话（多轮对话）
 * 会话列表、标题、消息都通过 @Trace 驱动侧边栏/消息区的刷新
 */
@ObservedV2
export class Conversation {
  private static seq: number = 0

  id: string
  @Trace title: string
  @Trace createdAt: number
  @Trace updatedAt: number
  @Trace messages: ChatMessage[] = []
  /** 前情摘要：最近窗口之前的旧消息压缩结果 */
  @Trace summary: string = ''
  /** 已纳入摘要的前缀消息条数 */
  @Trace summarizedCount: number = 0
  /** 摘要更新时间 */
  @Trace summaryUpdatedAt: number = 0
  /** 摘要请求进行中（仅内存，不持久化） */
  summaryBusy: boolean = false
  /** 摘要失效版本号，用于丢弃过期异步结果（仅内存，不持久化） */
  summaryVersion: number = 0

  constructor(title: string) {
    Conversation.seq += 1
    this.id = `${Date.now()}-${Conversation.seq}`
    this.title = title
    this.createdAt = Date.now()
    this.updatedAt = this.createdAt
  }

  /** 从持久化数据恢复 */
  static restore(id: string, title: string, createdAt: number, updatedAt: number,
    messages: ChatMessage[], summary: string = '', summarizedCount: number = 0,
    summaryUpdatedAt: number = 0): Conversation {
    const conversation = new Conversation(title)
    if (id.length > 0) {
      conversation.id = id
    }
    conversation.createdAt = createdAt > 0 ? createdAt : Date.now()
    conversation.updatedAt = updatedAt > 0 ? updatedAt : conversation.createdAt
    conversation.messages = messages
    conversation.summary = summary
    conversation.summarizedCount = Math.min(Math.max(summarizedCount, 0), messages.length)
    conversation.summaryUpdatedAt = summaryUpdatedAt
    return conversation
  }

  /** 清空摘要（编辑/删除早期消息后调用）；summaryBusy 交给进行中的请求收尾 */
  resetSummary(): void {
    this.summary = ''
    this.summarizedCount = 0
    this.summaryUpdatedAt = 0
    this.summaryVersion += 1
  }

  get hasMessages(): boolean {
    return this.messages.length > 0
  }

  get titleOrDefault(): string {
    return this.title.trim().length > 0 ? this.title : DEFAULT_CONVERSATION_TITLE
  }

  /** 侧边栏预览：最后一条有内容的消息 */
  get preview(): string {
    for (let i = this.messages.length - 1; i >= 0; i--) {
      const text = this.messages[i].content.trim()
      if (text.length > 0) {
        const oneLine = text.split('\n').join(' ')
        return oneLine.length > 40 ? `${oneLine.substring(0, 40)}…` : oneLine
      }
    }
    return '空对话'
  }

  /** 侧边栏时间：今天显示 HH:mm，其他日期显示 MM-DD */
  get timeLabel(): string {
    const date = new Date(this.updatedAt)
    const now = new Date()
    const sameDay = date.getFullYear() === now.getFullYear() &&
      date.getMonth() === now.getMonth() &&
      date.getDate() === now.getDate()
    if (sameDay) {
      return `${twoDigits(date.getHours())}:${twoDigits(date.getMinutes())}`
    }
    return `${twoDigits(date.getMonth() + 1)}-${twoDigits(date.getDate())}`
  }

  /** 追加一条消息并刷新更新时间 */
  addMessage(message: ChatMessage): void {
    const next = this.messages.slice()
    next.push(message)
    this.messages = next
    this.updatedAt = Date.now()
  }
}
