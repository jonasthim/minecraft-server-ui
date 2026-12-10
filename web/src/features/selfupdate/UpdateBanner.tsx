import { useEffect, useState } from 'react';
import { Alert, Anchor, Group, Text } from '@mantine/core';
import { Link } from 'react-router-dom';
import { api } from '../../api/client';
import type { components } from '../../api/schema';
import { useAuth } from '../auth/AuthProvider';

type Status = components['schemas']['SelfUpdateStatus'];
type Discovery = components['schemas']['SelfUpdateDiscovery'];
const dismissedKey = 'minecraft-ui.update-dismissed';
const recheckMs = 6 * 60 * 60 * 1000;

// Administrators see when a newer stable manager release is published. This
// only reads release metadata (server-cached); verification and activation
// stay on the explicit Manager updates page. Failures are silent here because
// that page reports them.
export function UpdateBanner() {
  const { user } = useAuth();
  const admin = user?.role === 'admin';
  const [release, setRelease] = useState<{ version: string; title: string } | null>(null);
  const [dismissed, setDismissed] = useState(() => { try { return localStorage.getItem(dismissedKey) ?? ''; } catch { return ''; } });
  useEffect(() => {
    if (!admin) { setRelease(null); return; }
    const controller = new AbortController();
    const check = async () => {
      try {
        const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(30000)]);
        const status = await api<Status>('/system/update', { signal });
        if (!status.trust_configured) { setRelease(null); return; }
        const found = await api<Discovery>('/system/update/discover', { method: 'POST', signal });
        if (controller.signal.aborted) return;
        setRelease(found.comparison === 'newer' && found.release ? { version: found.release.version, title: found.release.title } : null);
      } catch { /* reported on the Manager updates page */ }
    };
    void check();
    const timer = window.setInterval(() => void check(), recheckMs);
    return () => { controller.abort(); window.clearInterval(timer); };
  }, [admin]);
  if (!admin || !release || dismissed === release.version) return null;
  const dismiss = () => { setDismissed(release.version); try { localStorage.setItem(dismissedKey, release.version); } catch { /* session only */ } };
  return <Alert color="forest" mb="lg" withCloseButton closeButtonLabel="Dismiss until the next release" onClose={dismiss} title={'Minecraft Server UI ' + release.version + ' is available'}>
    <Group gap="xs" wrap="wrap"><Text size="sm" style={{ overflowWrap: 'anywhere' }}>{release.title}</Text><Anchor component={Link} to="/settings/update" size="sm">Review and verify the update</Anchor></Group>
  </Alert>;
}
