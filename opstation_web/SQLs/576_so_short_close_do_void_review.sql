-- 576: SO short close and DO void, both flagged for admin review.
-- Sales order: short close (direct) keeps who/when/why, and whether an admin has reviewed it.
alter table sales_orders
  add column if not exists short_closed_at timestamptz,
  add column if not exists short_closed_by text,
  add column if not exists short_close_reason text,
  add column if not exists short_close_reviewed_at timestamptz,
  add column if not exists short_close_reviewed_by text;

-- Delivery order: a void now carries a mandatory reason and waits for an admin to mark it reviewed.
alter table delivery_orders
  add column if not exists void_reason text,
  add column if not exists void_by text,
  add column if not exists void_reviewed_at timestamptz,
  add column if not exists void_reviewed_by text;

notify pgrst, 'reload schema';
