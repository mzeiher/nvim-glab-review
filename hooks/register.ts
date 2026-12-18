import type { EngineInterface, Register } from 'claude-code'

type Message = {
  kind: 'comments' | 'ask'
  session: string
  ids: string[]
  text: string
}

function isMessage(value: unknown): value is Message {
  if (typeof value !== 'object' || value === null) return false
  if (!('kind' in value) || !('session' in value)) return false
  if (!('ids' in value) || !('text' in value)) return false
  if (value.kind !== 'comments' && value.kind !== 'ask') return false
  if (typeof value.session !== 'string' || typeof value.text !== 'string') return false
  return Array.isArray(value.ids) && value.ids.every(id => typeof id === 'string')
}

const START = /\bglab-review\s+start\b/

let isWatching = false
let isStartPending = false

async function report($: EngineInterface, args: string[], stdin = '') {
  const { exitCode, stderr } = await $.process.run(
    [`${$.plugin.root}/bin/glab-review`, ...args],
    { env: await $.process.hookEnv(), stdin },
  )
  if (exitCode !== 0) throw new Error(stderr)
}

async function answer($: EngineInterface, { session, ids, text }: Message) {
  let body: string
  try {
    const reply = await $.model.fork({ prompt: text })
    body = reply.isAnswered ? reply.text : `_No answer: ${reply.reason}_`
  } catch (error) {
    body = `_No answer: ${String(error)}_`
  }
  await report($, ['answer', session, ...ids], body)
}

async function submit($: EngineInterface, { session, ids, text }: Message) {
  let drop: string | undefined
  try {
    drop = (await $.prompt.submit({ text })).drop
  } catch (error) {
    drop = String(error)
  }
  await report($, ['ack', session, drop === undefined ? 'delivered' : 'returned', ...ids])
  if (drop !== undefined) {
    $.ui.toast(`nvim review: comments are back in the queue (${drop})`)
  }
}

async function deliver($: EngineInterface, line: string) {
  try {
    const message: unknown = JSON.parse(line)
    if (!isMessage(message)) throw new Error(`unexpected message ${line}`)
    if (message.kind === 'ask') await answer($, message)
    else await submit($, message)
  } catch (error) {
    $.ui.toast(`nvim review: ${String(error)}`)
  }
}

async function watch($: EngineInterface) {
  if (isWatching) {
    isStartPending = true
    return
  }
  isWatching = true
  try {
    const child = $.process.spawn({
      argv: [`${$.plugin.root}/bin/glab-review`, 'watch'],
      env: await $.process.hookEnv(),
    })
    let buffered = ''
    let errors = ''
    for await (const { stream, text } of child) {
      if (stream === 'stderr') {
        errors += text
        continue
      }
      const lines = (buffered + text).split('\n')
      buffered = lines.pop() ?? ''
      for (const line of lines) void deliver($, line)
    }
    if (errors !== '') {
      $.ui.log(errors, { to: 'debug' })
      $.ui.toast('nvim review: stopped listening; run glab-review start again')
    }
  } finally {
    isWatching = false
  }
  if (isStartPending) {
    isStartPending = false
    void watch($)
  }
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    void watch($)
    return started
  })

  on('tool.call', { tool: 'Bash' }, async ($, e, next) => {
    const ran = await next(e)
    if (START.test(e.command)) void watch($)
    return ran
  })
}
