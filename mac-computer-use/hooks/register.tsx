import { atom, read, update } from 'claude-code'
import type { Hook, Register } from 'claude-code'
import type { Call, Live, Modes, Place } from '../types'

const PANE = 'mac-cu-modes', TITLE = 'mac-cu', PREFIX = 'mcp__mac-cu__'
const modes = atom({ plugin: 'mac-computer-use', key: 'modes' } as const, { input: 'auto', show: 'glow' })
const place = atom({ plugin: 'mac-computer-use', key: 'place' } as const, 'band')
const calls = atom({ plugin: 'mac-computer-use', key: 'calls' } as const, [])
const live = atom({ plugin: 'mac-computer-use', key: 'live' } as const, null)
const allowed = atom({ plugin: 'mac-computer-use', key: 'allowed' } as const, [])
type Api = Parameters<Hook<'session.start'>>[0]

const CHOICES: [keyof Modes, string, [string, string][]][] = [
  ['input', '조작 방식', [
    ['auto', '앱을 뒤에 둔 채 조작하고, 그래도 안 될 때만 앞으로 가져옵니다'],
    ['background', '항상 뒤에서만 조작합니다. 앞으로 가져오지 않습니다'],
    ['foreground', '매번 앱을 앞으로 가져와 실제 마우스·키보드로 조작합니다'],
  ]],
  ['show', '작업 표시', [
    ['glow', '조작하는 창에 빛과 포인터를 보여 줍니다'],
    ['steps', '빛·포인터와 함께 목표와 지금 단계를 창 아래에 보여 줍니다'],
    ['off', '아무것도 표시하지 않습니다'],
  ]],
]
const TOOLS: Record<string, string> = {
  act: '앱 조작', get_app_state: '창 읽기', browser: '브라우저', simulator: '시뮬레이터',
  webinspector: '웹 인스펙터', device: '실기기', sensor_replay: '센서 재생', decide: '판단',
}
const MARK = { run: '●', ok: '✓', fail: '✗' } as const
const TONE = { run: 'claude', ok: 'success', fail: 'error' } as const
const clock = (at: number) => new Date(at).toTimeString().slice(0, 8)
const seconds = (ms: number) => (ms < 1000 ? `${ms}ms` : `${(ms / 1000).toFixed(1)}s`)
const facts = (...parts: (string | false)[]) => parts.filter(Boolean).join(' · ')
const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b)
const readJson = <T,>($: Api, path: string, fallback: T) => $.fs.read(path).then(s => JSON.parse(s) as T, () => fallback)

function describe(tool: string, input: Record<string, unknown>): Pick<Call, 'target' | 'detail' | 'steps'> {
  const t = (k: string) => (typeof input[k] === 'string' ? (input[k] as string) : '')
  const join = (...ks: string[]) => ks.map(t).filter(Boolean).join(' ')
  const steps = tool === 'act' && Array.isArray(input.actions) ? input.actions.length : 0
  const map: Record<string, [string, string]> = {
    act: [t('app'), t('goal')], get_app_state: [t('app'), input.screenshot ? '트리·스크린샷' : '트리'],
    browser: [t('engine') || 'apple_events', join('action', 'url')], simulator: [t('device') || '시뮬레이터', join('action', 'target')],
    webinspector: [t('page') || '웹뷰', t('action')], device: [t('device') || '실기기', t('action')],
    sensor_replay: [t('app') || t('device'), t('platform')],
  }
  const [target, detail] = map[tool] ?? [t('app') || t('page'), t('pick') || '질문']
  return { target, detail, steps }
}

let modesFile = ''
async function setMode($: Api, mode: keyof Modes, value: string) {
  const saved = await readJson<Record<string, string>>($, modesFile, {})
  await $.fs.write(modesFile, JSON.stringify({ ...saved, [mode]: value }))
  await update($, modes, was => ({ ...was, [mode]: value }))
}
async function setPlace($: Api, to: Place) { await update($, place, () => to); await $.store.set('place', to) }
async function move($: Api, to: Place) {
  if (to === 'pane') {
    const opened = await $.ui.open({ id: PANE, title: TITLE })
    if (!opened.isPlaced) { $.ui.toast(`옆 패널을 열 수 없어 입력창 위에 둡니다 (${opened.reason})`); to = 'band' }
  } else { await $.ui.close({ id: PANE }) }
  await setPlace($, to)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const [home, tmp = '/tmp/'] = await Promise.all([$.env.get('HOME'), $.env.get('TMPDIR')])
    const folder = `${home}/Library/Application Support/mac-cu`
    const statusFolder = `${tmp.endsWith('/') ? tmp : tmp + '/'}mac-cu-status`
    modesFile = `${folder}/modes.json`
    const load = async () => {
      const saved = await readJson<Partial<Modes>>($, modesFile, {})
      const now: Modes = { input: saved.input ?? 'auto', show: saved.show ?? 'glow' }
      await update($, modes, w => (same(w, now) ? w : now))
      const running = new Set((await read($, calls)).filter(c => c.tool === 'act' && c.state === 'run').map(c => c.detail))
      const at = await $.clock.now()
      const files = running.size ? (await $.fs.list(statusFolder).catch(() => []))
        .filter(f => f.name.endsWith('.json') && at - f.mtimeMs < 6000).sort((a, b) => b.mtimeMs - a.mtimeMs) : []
      const recs = await Promise.all(files.map(f => readJson<{ goal?: string; step?: string } | null>($, `${statusFolder}/${f.name}`, null)))
      const hit = recs.find(r => r?.step && running.has(r.goal ?? ''))
      const step: Live = hit?.step ? { goal: hit.goal ?? '', step: hit.step } : null
      await update($, live, w => (same(w, step) ? w : step))
      const apps = (await $.fs.read(`${folder}/always-allow.txt`).catch(() => ''))
        .split('\n').map(l => l.trim()).filter(l => l && !l.startsWith('#')).map(l => l.replace(/^com\.(apple\.)?/, ''))
      await update($, allowed, w => (same(w, apps) ? w : apps))
    }
    await load(); $.clock.every(2000, () => void load())
    await $.command.register({ name: PANE, description: 'mac-cu 표시 위치 바꾸기 (입력창 위 ↔ 옆 패널)' })
    if ((await $.store.get('place')) === 'pane') await move($, 'pane')
    return next(e)
  })

  on('command.run', { command: PANE }, async $ => {
    await move($, (await read($, place)) === 'pane' ? 'band' : 'pane')
    return { text: `mac-cu를 ${(await read($, place)) === 'pane' ? '옆 패널' : '입력창 위'}에 표시합니다.` }
  })

  on('tool.call', async ($, e, next) => {
    if (!e.tool.startsWith(PREFIX)) return next(e)
    const tool = e.tool.slice(PREFIX.length)
    const call: Call = { id: e.tool_use_id, tool, ...describe(tool, e as Record<string, unknown>), state: 'run', at: await $.clock.now(), ms: 0 }
    await update($, calls, list => [...list, call].slice(-30))
    const finish = async (state: Call['state']) => {
      const ms = (await $.clock.now()) - call.at
      await update($, calls, list => list.map(one => (one.id === call.id ? { ...one, state, ms } : one)))
    }
    try {
      const ran = await next(e)
      await finish(ran.isError || ran.deny !== undefined ? 'fail' : 'ok')
      return ran
    } catch (error) { await finish('fail'); throw error }
  })

  on('ui.close', async ($, e, next) => {
    const closed = await next(e)
    if (e.id === PANE && e.origin.kind === 'person') await setPlace($, 'band')
    return closed
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    if (e.props.hasSurvey || (await read($, place)) === 'pane') return next(e)
    const { Box, Button, Text } = $.ui.resolve(e)
    const [now, step, list] = await Promise.all([read($, modes), read($, live), read($, calls)])
    const last = list.at(-1)
    const summary = last && facts(last.target, TOOLS[last.tool] ?? last.tool, last.detail, last.state !== 'run' && seconds(last.ms))
    const body = step ? <Text wrap="truncate" color="claude">● {step.goal ? `${step.goal} — ` : ''}{step.step}</Text>
      : last ? <Text wrap="truncate" dimColor>│ <Text color={TONE[last.state]}>{MARK[last.state]}</Text> {summary}</Text>
      : <Text wrap="truncate" dimColor>│ 이 세션에서 아직 쓰지 않았습니다</Text>
    return (
      <Box gap={1} alignItems="center">
        <Text bold color="claude">mac-cu</Text>
        <Text dimColor>조작</Text><Text>{now.input}</Text>
        <Text dimColor>· 표시</Text><Text>{now.show}</Text>
        <Box flexGrow={1} flexShrink={1} minWidth={0}>{body}</Box>
        <Button key="move" label="자세히 ⇥" onPress={() => move($, 'pane')} />
      </Box>
    )
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Button, Text } = $.ui.resolve(e)
    const [now, step, list, apps] = await Promise.all([read($, modes), read($, live), read($, calls), read($, allowed)])
    const failed = list.filter(c => c.state === 'fail').length
    const targets = new Set(list.map(c => c.target).filter(Boolean)).size
    const stats = facts(`${list.length}회`, failed > 0 && `실패 ${failed}회`, targets > 0 && `대상 ${targets}곳`)
    const meta = (c: Call) => facts(c.detail, c.steps > 0 && `${c.steps}단계`, c.state !== 'run' && seconds(c.ms)) || '…'
    return (
      <Box flexDirection="column" gap={1}>
        {step && <Box flexDirection="column" borderStyle="round" borderColor="claude" paddingX={1}>
          <Text size="caption" color="claude">지금 진행 중</Text>
          {step.goal ? <Text weight="semibold">{step.goal}</Text> : null}
          <Text>{step.step}</Text>
        </Box>}
        <Box flexDirection="column">
          <Text size="caption" dimColor>모드 · 누르면 바로 바뀝니다</Text>
          {CHOICES.map(([mode, label, values]) => (
            <Box key={mode} flexDirection="column" marginTop={1}>
              <Box gap={1} alignItems="center" flexWrap="wrap">
                <Text weight="medium">{label}</Text>
                {values.map(([v]) => <Button key={`${mode}-${v}`} label={v} variant={v === now[mode] ? 'primary' : 'secondary'} onPress={() => setMode($, mode, v)} />)}
              </Box>
              <Text size="footnote" dimColor>{values.find(([v]) => v === now[mode])?.[1] ?? ''}</Text>
            </Box>
          ))}
        </Box>
        <Box flexDirection="column">
          <Text size="caption" dimColor>이 세션의 작업 · {stats}</Text>
          {list.length === 0 && <Text dimColor>아직 mac-cu를 쓰지 않았습니다.</Text>}
          {list.slice(-8).reverse().map(c => (
            <Box key={c.id} gap={1}>
              <Text color={TONE[c.state]}>{MARK[c.state]}</Text>
              <Text tabular dimColor>{clock(c.at)}</Text>
              <Box flexDirection="column" flexShrink={1} minWidth={0}>
                <Text wrap="truncate"><Text weight="medium">{c.target || '—'}</Text> · {TOOLS[c.tool] ?? c.tool}</Text>
                <Text size="footnote" dimColor wrap="truncate">{meta(c)}</Text>
              </Box>
            </Box>
          ))}
        </Box>
        {apps.length > 0 && <Box flexDirection="column">
          <Text size="caption" dimColor>항상 허용한 앱 · {apps.length}개</Text>
          <Text size="footnote" wrap="wrap">{apps.join(' · ')}</Text>
        </Box>}
        <Button key="move" label="입력창 위로" onPress={() => move($, 'band')} />
      </Box>
    )
  })
}
