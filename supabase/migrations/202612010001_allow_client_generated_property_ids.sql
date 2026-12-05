-- Offline-first property creation uses client-generated UUIDs so local followups can reference a property before sync.
-- RLS still enforces active-user status and owner_id; clients cannot update the id after insertion.
GRANT INSERT (id) ON TABLE public.properties TO authenticated;

COMMENT ON COLUMN public.properties.id IS
  'UUID primary key; authenticated clients may supply a UUID for conflict-safe offline creation. RLS validates ownership.';
