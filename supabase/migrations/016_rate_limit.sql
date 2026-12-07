-- ============================================================
-- 016 — Rate limit en Supabase (reemplaza Upstash Redis)
--
-- Contador compartido entre todas las instancias serverless, sin
-- depender de un servicio externo. Ventana fija por clave.
--
-- Solo lo usa el servidor con service role (src/lib/rate-limit.ts).
-- anon y authenticated no tienen acceso a la tabla ni a la función.
-- ============================================================

CREATE TABLE IF NOT EXISTS public.rate_limits (
  key       text        PRIMARY KEY,
  count     integer     NOT NULL,
  reset_at  timestamptz NOT NULL
);

ALTER TABLE public.rate_limits ENABLE ROW LEVEL SECURITY;
-- Sin políticas: con RLS activo y sin políticas, nadie fuera de
-- service_role puede leer ni escribir.

REVOKE ALL ON public.rate_limits FROM PUBLIC, anon, authenticated;
GRANT  SELECT, INSERT, UPDATE, DELETE ON public.rate_limits TO service_role;

-- Registra un intento y dice si está permitido.
-- Atómico: INSERT ... ON CONFLICT bloquea la fila, así que dos
-- peticiones simultáneas con la misma clave no se saltan el límite.
CREATE OR REPLACE FUNCTION public.check_rate_limit(
  p_key       text,
  p_max       integer,
  p_window_ms integer
)
RETURNS TABLE (allowed boolean, remaining integer, reset_at_ms bigint)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count    integer;
  v_reset_at timestamptz;
BEGIN
  INSERT INTO public.rate_limits AS rl (key, count, reset_at)
  VALUES (p_key, 1, now() + make_interval(secs => p_window_ms / 1000.0))
  ON CONFLICT (key) DO UPDATE
    SET count    = CASE WHEN rl.reset_at <= now() THEN 1 ELSE rl.count + 1 END,
        reset_at = CASE WHEN rl.reset_at <= now() THEN EXCLUDED.reset_at ELSE rl.reset_at END
  RETURNING rl.count, rl.reset_at INTO v_count, v_reset_at;

  -- Limpieza ocasional de ventanas vencidas para que la tabla no crezca.
  IF random() < 0.02 THEN
    DELETE FROM public.rate_limits WHERE reset_at < now();
  END IF;

  RETURN QUERY SELECT
    v_count <= p_max,
    GREATEST(p_max - v_count, 0),
    (extract(epoch FROM v_reset_at) * 1000)::bigint;
END;
$$;

REVOKE ALL     ON FUNCTION public.check_rate_limit(text, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.check_rate_limit(text, integer, integer) TO service_role;
