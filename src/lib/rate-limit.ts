import 'server-only';
import { getAdminClient } from '@/lib/supabase/admin';

export interface RateLimitResult {
  allowed:   boolean;
  remaining: number;
  resetAt:   number;
}

// Tiempo máximo de espera a Supabase antes de usar el respaldo en memoria.
// Evita que un formulario se quede colgado si la base tarda en responder.
const SUPABASE_TIMEOUT_MS = 2_000;

// ── Supabase (producción) ─────────────────────────────────────────────────────
// Contador compartido entre todas las instancias serverless.
// Tabla y función definidas en supabase/migrations/016_rate_limit.sql.

interface RpcRow { allowed: boolean; remaining: number; reset_at_ms: number }

async function checkSupabase(identifier: string, max: number, windowMs: number): Promise<RateLimitResult> {
  const { data, error } = await getAdminClient()
    .rpc('check_rate_limit', { p_key: identifier, p_max: max, p_window_ms: windowMs })
    .abortSignal(AbortSignal.timeout(SUPABASE_TIMEOUT_MS));

  if (error) throw error;
  const row = (data as RpcRow[] | null)?.[0];
  if (!row) throw new Error('check_rate_limit no devolvió resultado');

  return { allowed: row.allowed, remaining: row.remaining, resetAt: Number(row.reset_at_ms) };
}

// ── Respaldo en memoria (si Supabase no responde) ────────────────────────────

interface Entry { count: number; resetAt: number }
const store = new Map<string, Entry>();

setInterval(() => {
  const now = Date.now();
  for (const [k, e] of store) if (e.resetAt < now) store.delete(k);
}, 60_000);

function checkMemory(identifier: string, max: number, windowMs: number): RateLimitResult {
  const now   = Date.now();
  const entry = store.get(identifier);

  if (!entry || entry.resetAt < now) {
    store.set(identifier, { count: 1, resetAt: now + windowMs });
    return { allowed: true, remaining: max - 1, resetAt: now + windowMs };
  }
  if (entry.count >= max) {
    return { allowed: false, remaining: 0, resetAt: entry.resetAt };
  }
  entry.count += 1;
  return { allowed: true, remaining: max - entry.count, resetAt: entry.resetAt };
}

// ── Interfaz pública ──────────────────────────────────────────────────────────

export async function checkRateLimit(
  key: string,
  max: number,
  windowMs: number,
): Promise<RateLimitResult> {
  try {
    return await checkSupabase(key, max, windowMs);
  } catch (err) {
    // Si Supabase no responde (caída, red, migración sin aplicar), los
    // formularios públicos no deben fallar: se usa el contador en memoria.
    console.error('[rate-limit] Supabase no disponible, usando respaldo en memoria:', err);
    return checkMemory(key, max, windowMs);
  }
}
