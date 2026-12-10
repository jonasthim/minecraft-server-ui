import { useEffect, useRef, useState } from 'react';
import { Alert, Anchor, Button, Group, Modal, NumberInput, Stack, Text } from '@mantine/core';
import { Link } from 'react-router-dom';
import { api } from '../../api/client';
import type { components } from '../../api/schema';
import { useAuth } from '../auth/AuthProvider';
import { jobHref } from '../jobs';
import type { LiveObservation } from './live';

type Detail = components['schemas']['InstanceDetail'];
type Request = components['schemas']['LifecycleRequest'];
type JobResponse = components['schemas']['LifecycleJobResponse'];
const message = (error: unknown) => error instanceof Error ? error.message : 'Request failed. Try again.';

// Quick start/stop from the server list. Uses the same lifecycle job API and
// normal (announced, countdown) stop as the server page; emergency stop,
// install and uninstall stay on the server page.
export function CardActions({ detail, live }: { detail: Detail; live?: LiveObservation }) {
  const { user } = useAuth();
  const lifetime = useRef(new AbortController());
  useEffect(() => { const controller = new AbortController(); lifetime.current = controller; return () => controller.abort(); }, []);
  const [busy, setBusy] = useState(false); const [error, setError] = useState(''); const [jobID, setJobID] = useState('');
  const [stopping, setStopping] = useState(false); const [countdown, setCountdown] = useState(300);
  const operator = user?.role === 'operator' || user?.role === 'admin';
  const state = live?.state;
  if (!operator || !state || live?.errors.length) return null;
  const id = detail.instance.id;
  const stopped = state.process === 'stopped' || state.process === 'crashed';
  async function operate(request: Pick<Request, 'operation'> & Partial<Request>) {
    setBusy(true); setError('');
    try {
      const signal = lifetime.current.signal;
      const body = { countdown_seconds: 300, emergency: false, ...request } satisfies Request;
      const result = await api<JobResponse>('/instances/' + encodeURIComponent(id) + '/lifecycle', { method: 'POST', body: JSON.stringify(body), signal });
      if (signal.aborted) return;
      setJobID(result.job.id); setStopping(false);
    } catch (error) { if (!lifetime.current.signal.aborted) setError(message(error)); }
    finally { if (!lifetime.current.signal.aborted) setBusy(false); }
  }
  return <Stack gap="xs">
    <Group gap="xs" wrap="wrap">
      {stopped && <Button size="xs" loading={busy} disabled={!state.installed || !detail.eula.accepted} onClick={() => void operate({ operation: 'start' })} aria-label={'Start ' + detail.instance.name}>Start</Button>}
      {state.process_running && <Button size="xs" variant="light" color="orange" disabled={busy} onClick={() => { setCountdown(300); setError(''); setStopping(true); }} aria-label={'Stop ' + detail.instance.name}>Stop</Button>}
    </Group>
    {stopped && !state.installed && <Text size="xs" c="dimmed">Install server files on the server page first.</Text>}
    {stopped && state.installed && !detail.eula.accepted && <Text size="xs" c="dimmed">An administrator must accept the Minecraft EULA before start.</Text>}
    {jobID && <Anchor size="sm" component={Link} to={jobHref(jobID)}>Operation queued · view progress</Anchor>}
    {error && !stopping && <Alert color="red" role="alert">{error}</Alert>}
    <Modal opened={stopping} onClose={() => !busy && setStopping(false)} title={'Stop ' + detail.instance.name} size="sm" closeOnEscape={!busy} closeOnClickOutside={!busy}>
      <Stack>
        <Text size="sm">Players are warned before the server stops. A cancelled countdown leaves the server running. For an emergency stop, use the server page.</Text>
        <NumberInput label="Warning countdown (seconds)" description="Default: five minutes." min={0} max={3600} allowDecimal={false} value={countdown} onChange={value => setCountdown(Number(value))} data-autofocus />
        {error && <Alert color="red" role="alert">{error}</Alert>}
        <Group justify="flex-end" wrap="wrap"><Button variant="default" disabled={busy} onClick={() => setStopping(false)}>Cancel</Button><Button color="orange" loading={busy} onClick={() => void operate({ operation: 'stop', countdown_seconds: countdown })}>Confirm stop</Button></Group>
      </Stack>
    </Modal>
  </Stack>;
}
