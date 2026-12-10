import { useEffect, useState, type ReactNode } from 'react'
import { AppShell, Burger, Button, Group, NavLink, ScrollArea, Select, Stack, Text, useMantineColorScheme } from '@mantine/core'
import { Link, useLocation, useNavigate } from 'react-router-dom'
import { useAuth } from '../features/auth/AuthProvider'
import { api } from '../api/client'
import { JobActivity } from '../features/jobs'
import { UpdateBanner } from '../features/selfupdate/UpdateBanner'
import type { components } from '../api/schema'
import { startMetricsPoll } from '../features/metrics/poll'
import { notifications } from '@mantine/notifications'
import { useDisclosure } from '@mantine/hooks'
import { IconCube, IconServer, IconUser, IconUsers, IconLock, IconHistory, IconListCheck, IconBell, IconRefresh } from '@tabler/icons-react'
import classes from './Shell.module.css'

type Detail = components['schemas']['InstanceDetail']

// Grass block: the one piece of Minecraft material in the neutral chrome.
export function BlockMark({ size = 22 }: { size?: number }) {
  return <svg className="app-block-mark" width={size} height={size} viewBox="0 0 34 34" aria-hidden="true"><path fill="#795438" d="M3 12h28v19H3z" /><path fill="#356c45" d="M3 3h28v12H20v4h-7v-6H3z" /><path fill="#92c29c" d="M3 3h28v4H3z" /><path fill="#a47b54" d="M7 21h5v5H7zm15-1h5v7h-5z" /></svg>
}

const SECTIONS: Record<string, string> = { players: 'Players', 'game-events': 'Game events', console: 'Console', world: 'World', map: 'Map', metrics: 'Metrics', backups: 'Backups', content: 'Content', modpack: 'Modpack', updates: 'Updates', schedules: 'Schedules' }
const PAGES: Record<string, string> = { '/catalog': 'Content catalogs', '/jobs': 'Jobs', '/account': 'Account', '/users': 'Users', '/settings/auth': 'Authentication', '/settings/notifications': 'Notifications', '/settings/update': 'Manager updates', '/audit': 'Audit log' }

function Breadcrumbs({ servers }: { servers: Detail[] }) {
  const { pathname } = useLocation()
  const match = /^\/instances\/([a-z0-9][a-z0-9-]{0,31})(?:\/([a-z-]+))?/.exec(pathname)
  const trail: { label: string; to?: string }[] = []
  if (match) {
    const name = servers.find(item => item.instance.id === match[1])?.instance.name ?? match[1]
    trail.push({ label: 'Servers', to: '/' }, match[2] ? { label: name, to: '/instances/' + match[1] } : { label: name })
    if (match[2]) trail.push({ label: SECTIONS[match[2]] ?? match[2] })
  } else {
    trail.push(pathname === '/' ? { label: 'Servers' } : { label: PAGES[pathname] ?? 'Page' })
  }
  return <nav aria-label="Breadcrumb" className={classes.crumbs}>{trail.map((item, index) => <Group key={index} gap={6} wrap="nowrap" style={{ minWidth: 0 }}>
    {index > 0 && <span className={classes.crumbSep} aria-hidden="true">/</span>}
    {item.to ? <Link to={item.to}>{item.label}</Link> : <span aria-current="page">{item.label}</span>}
  </Group>)}</nav>
}

export function Shell({ children }: { children: ReactNode }) {
  const [opened, { toggle, close }] = useDisclosure()
  const { user, logout } = useAuth()
  const { pathname } = useLocation()
  const navigate = useNavigate()
  const { colorScheme, setColorScheme } = useMantineColorScheme()
  const [servers, setServers] = useState<{ scope: string; values: Detail[] }>({ scope: '', values: [] })
  const [serverError, setServerError] = useState('')
  const scope = String(user?.id) + ':' + user?.role
  const currentId = /^\/instances\/([a-z0-9][a-z0-9-]{0,31})(?:\/|$)/.exec(pathname)?.[1]
  useEffect(() => startMetricsPoll(signal => api<{ instances: Detail[] }>('/instances', { signal: AbortSignal.any([signal, AbortSignal.timeout(10000)]) }), data => { setServers({ scope, values: data.instances }); setServerError('') }, () => setServerError('Server list unavailable'), 30000), [scope, pathname])
  const choices = servers.scope === scope ? servers.values : []
  const groups = [
    { label: 'Servers', links: [
      { to: '/', label: 'Servers', icon: IconServer },
      { to: '/catalog', label: 'Content catalogs', icon: IconCube },
      { to: '/jobs', label: 'Jobs', icon: IconListCheck },
      { to: '/account', label: 'Account', icon: IconUser },
    ] },
    ...(user?.role === 'admin' ? [{ label: 'Administration', links: [
      { to: '/users', label: 'Users', icon: IconUsers },
      { to: '/settings/auth', label: 'Authentication', icon: IconLock },
      { to: '/settings/notifications', label: 'Notifications', icon: IconBell },
      { to: '/settings/update', label: 'Manager updates', icon: IconRefresh },
      { to: '/audit', label: 'Audit log', icon: IconHistory },
    ] }] : []),
  ]
  const isActive = (to: string) => to === '/' ? pathname === '/' || pathname.startsWith('/instances/') : pathname === to
  return <><a className={classes.skipLink} href="#main-content">Skip to content</a><AppShell header={{ height: 48 }} navbar={{ width: 232, breakpoint: 'sm', collapsed: { mobile: !opened } }} padding={{ base: 'md', md: 'xl' }}>
    <AppShell.Header className={classes.header}><Group h="100%" px="md" justify="space-between" wrap="nowrap">
      <Group gap="sm" wrap="nowrap" style={{ minWidth: 0 }}>
        <Burger opened={opened} onClick={toggle} hiddenFrom="sm" size="sm" aria-label={opened ? 'Close navigation' : 'Open navigation'} aria-expanded={opened} aria-controls="app-navigation" />
        <Link to="/" aria-label="Minecraft Server UI home" style={{ display: 'flex' }} className="app-mobile-brand"><BlockMark /></Link>
        <Breadcrumbs servers={choices} />
      </Group>
      <Group gap="xs" wrap="nowrap">
        <JobActivity />
        <Select aria-label="Appearance" w={96} size="xs" allowDeselect={false} data={[{ value: 'auto', label: 'System' }, { value: 'light', label: 'Light' }, { value: 'dark', label: 'Dark' }]} value={colorScheme} onChange={value => { if (value === 'auto' || value === 'light' || value === 'dark') setColorScheme(value) }} />
      </Group>
    </Group></AppShell.Header>
    <AppShell.Navbar id="app-navigation" className={classes.navbar} aria-label="Main navigation">
      <Link to="/" className={classes.brand} onClick={close}><BlockMark /><span className={classes.wordmark}>Minecraft Server UI</span></Link>
      <ScrollArea style={{ flex: 1 }} px="xs" py="xs">
        <Stack gap={4} px={4} pb="xs">
          <Select label="Selected server" placeholder="Choose server" size="xs" searchable value={currentId ?? null} data={choices.map(({ instance }) => ({ value: instance.id, label: instance.name }))} onChange={value => { if (value) { void navigate('/instances/' + encodeURIComponent(value)); close() } }} />
          {serverError && <Text size="xs" c="dimmed">{serverError}</Text>}
        </Stack>
        {groups.map(group => <div key={group.label}><span className={classes.groupLabel}>{group.label}</span><Stack gap={2}>
          {group.links.map(({ to, label, icon: Icon }) => <NavLink key={to} component={Link} to={to} label={label} className={classes.link} variant="subtle"
            leftSection={<span className={classes.linkIcon}><Icon size={18} stroke={1.8} /></span>} active={isActive(to)} aria-current={isActive(to) ? 'page' : undefined} onClick={close} />)}
        </Stack></div>)}
      </ScrollArea>
      <div className={classes.navFooter}><Stack gap={2}>
        <Text size="sm" px={8} fw={500} style={{ overflowWrap: 'anywhere' }}>{user?.display_name || user?.username}</Text>
        <Text size="xs" px={8} c="dimmed">{user?.role === 'admin' ? 'Administrator' : user?.role === 'operator' ? 'Operator' : 'Viewer'}</Text>
        <Button className={classes.signOut} variant="subtle" color="gray" size="xs" onClick={() => { void logout().catch((error: unknown) => notifications.show({ color: 'red', title: 'Sign out failed', message: error instanceof Error ? error.message : 'Try again' })) }}>Sign out</Button>
      </Stack></div>
    </AppShell.Navbar>
    <AppShell.Main component="div" className={classes.main}><main id="main-content" tabIndex={-1} className="app-content"><UpdateBanner />{children}</main></AppShell.Main>
  </AppShell></>
}
