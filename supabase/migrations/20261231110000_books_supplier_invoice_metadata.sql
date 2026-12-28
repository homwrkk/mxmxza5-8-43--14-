alter table public.books_expenses
  add column if not exists supplier_invoice_number text,
  add column if not exists supplier_invoice_due_date date;

update public.books_expenses as expense
   set supplier_invoice_number = nullif(trim(receipt.invoice_number), ''),
       supplier_invoice_due_date = receipt.due_date
  from public.books_receipts as receipt
 where receipt.expense_id = expense.id
   and receipt.document_kind = 'supplier_invoice'
   and (
     expense.supplier_invoice_number is distinct from nullif(trim(receipt.invoice_number), '')
     or expense.supplier_invoice_due_date is distinct from receipt.due_date
   );

drop function if exists public.approve_books_receipt(uuid, text, date, char, numeric, numeric, boolean, boolean, text, boolean);

create function public.approve_books_receipt(
  p_receipt_id uuid,
  p_description text,
  p_expense_date date,
  p_currency_code char(3),
  p_amount numeric,
  p_tax_amount numeric,
  p_vat_recoverable boolean,
  p_total_override boolean,
  p_total_override_reason text,
  p_date_not_on_receipt boolean,
  p_supplier_invoice_number text,
  p_supplier_invoice_due_date date
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  receipt public.books_receipts;
  new_expense_id uuid;
  approver_name text;
  override_reason text;
  supplier_invoice_number_clean text := nullif(trim(coalesce(p_supplier_invoice_number, '')), '');
begin
  select * into receipt
    from public.books_receipts
   where id = p_receipt_id
     and organization_id in (select public.user_books_organization_ids())
   for update;

  if not found then
    raise exception 'Receipt not found';
  end if;
  if receipt.document_kind = 'sales_invoice' then
    raise exception 'Sales invoices are approved as invoices, not expenses';
  end if;
  if receipt.status <> 'ready' then
    raise exception 'Receipt is not ready for approval';
  end if;
  if receipt.document_kind = 'supplier_invoice' and supplier_invoice_number_clean is null then
    raise exception 'Supplier invoice number is required';
  end if;
  if receipt.document_kind = 'supplier_invoice' and p_supplier_invoice_due_date is not null and p_supplier_invoice_due_date < p_expense_date then
    raise exception 'Supplier invoice due date must be on or after the invoice date';
  end if;

  override_reason := nullif(trim(coalesce(p_total_override_reason, '')), '');
  if coalesce(p_total_override, false) and override_reason is null then
    raise exception 'A reason is required to approve a receipt whose total differs from the receipt';
  end if;

  select coalesce(
           nullif(trim(concat_ws(' ', profile.first_name, profile.last_name)), ''),
           profile.email,
           auth_user.email
         )
    into approver_name
    from auth.users auth_user
    left join public.user_profiles profile on profile.user_id = auth_user.id
   where auth_user.id = auth.uid();

  insert into public.books_expenses (
    organization_id, description, expense_date, expense_at, currency_code, amount, tax_amount, vat_recoverable,
    receipt_url, approved_by, approved_by_name, receipt_total_override, total_override_reason, date_not_on_receipt,
    supplier_invoice_number, supplier_invoice_due_date, payment_status
  ) values (
    receipt.organization_id, p_description, p_expense_date, now(), p_currency_code, p_amount, p_tax_amount,
    coalesce(p_vat_recoverable, false) and exists (
      select 1
        from public.books_organizations organization
       where organization.id = receipt.organization_id
         and organization.vat_registered
    ),
    receipt.receipt_url, auth.uid(), approver_name, coalesce(p_total_override, false),
    case when coalesce(p_total_override, false) then override_reason end,
    coalesce(p_date_not_on_receipt, false),
    case when receipt.document_kind = 'supplier_invoice' then supplier_invoice_number_clean end,
    case when receipt.document_kind = 'supplier_invoice' then p_supplier_invoice_due_date end,
    case when receipt.document_kind = 'supplier_invoice' then 'unpaid' else 'paid' end
  )
  returning id into new_expense_id;

  update public.books_receipts
     set status = 'approved',
         expense_id = new_expense_id
   where id = receipt.id;

  return new_expense_id;
end;
$$;

revoke all on function public.approve_books_receipt(uuid, text, date, char, numeric, numeric, boolean, boolean, text, boolean, text, date) from public, anon;
grant execute on function public.approve_books_receipt(uuid, text, date, char, numeric, numeric, boolean, boolean, text, boolean, text, date) to authenticated;
