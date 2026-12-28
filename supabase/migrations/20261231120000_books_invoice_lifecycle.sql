alter table public.books_invoices
  add column if not exists paid_on date;

create or replace function public.post_books_paid_invoice()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if new.status = 'paid'
     and (tg_op = 'INSERT' or old.status is distinct from 'paid')
     and not exists (select 1 from public.worker_task_invoices invoice_link where invoice_link.invoice_id = new.id) then
    perform public.post_books_journal_entry(new.organization_id, 'invoice_payment', new.id, coalesce(new.paid_on, current_date), 'Payment received for invoice ' || new.invoice_number, '1000', '1100', new.total, new.currency_code, auth.uid());
  end if;
  return new;
end;
$$;

create or replace function public.update_books_invoice_status(
  p_invoice_id uuid,
  p_status text,
  p_effective_date date default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  invoice_row public.books_invoices%rowtype;
  original_transaction_id uuid;
  reversal_transaction_id uuid;
begin
  if p_status not in ('sent', 'paid', 'void') then
    raise exception 'Unsupported invoice status';
  end if;

  select * into invoice_row
    from public.books_invoices
   where id = p_invoice_id
     and organization_id in (select public.user_books_organization_ids())
   for update;
  if not found then
    raise exception 'Invoice not found';
  end if;

  if invoice_row.invoice_number ~ '^(HOTEL|MENU|EVENT|TASK)-'
     or exists (select 1 from public.worker_task_invoices link where link.invoice_id = invoice_row.id) then
    raise exception 'This invoice is managed by its source and cannot be changed here';
  end if;

  if p_status = 'sent' then
    if invoice_row.status <> 'draft' or invoice_row.scanned_receipt_id is not null then
      raise exception 'Only draft invoices can be marked sent';
    end if;
  elsif invoice_row.scanned_receipt_id is not null and invoice_row.status = 'draft' then
    raise exception 'Approve the scanned invoice before changing its status';
  elsif p_status = 'paid' and invoice_row.status not in ('sent', 'overdue') then
    raise exception 'Only sent or overdue invoices can be marked paid';
  elsif p_status = 'void' and invoice_row.status not in ('draft', 'sent', 'overdue') then
    raise exception 'Only draft, sent, or overdue invoices can be voided';
  end if;

  if p_status in ('paid', 'void') then
    if p_effective_date is null then
      raise exception 'A date is required';
    end if;
    if p_effective_date < invoice_row.issue_date then
      raise exception 'The date cannot be before the invoice issue date';
    end if;
  end if;

  if p_status = 'void' then
    select id into original_transaction_id
      from public.books_journal_transactions
     where organization_id = invoice_row.organization_id
       and source_type = 'sales_invoice_recognition'
       and source_id = invoice_row.id;

    if original_transaction_id is not null then
      insert into public.books_journal_transactions (
        organization_id, source_type, source_id, transaction_date, description, created_by
      ) values (
        invoice_row.organization_id, 'sales_invoice_void', invoice_row.id, p_effective_date,
        'Void sales invoice ' || invoice_row.invoice_number,
        coalesce(auth.uid(), (select owner_id from public.books_organizations where id = invoice_row.organization_id))
      )
      on conflict do nothing
      returning id into reversal_transaction_id;

      if reversal_transaction_id is null then
        raise exception 'The reversal for this invoice has already been posted';
      end if;

      insert into public.books_journal_lines (transaction_id, account_id, debit, credit, currency_code, exchange_rate)
      select reversal_transaction_id, line.account_id, line.credit, line.debit, line.currency_code, line.exchange_rate
        from public.books_journal_lines line
       where line.transaction_id = original_transaction_id;
    end if;
  end if;

  update public.books_invoices
     set status = p_status,
         paid_on = case when p_status = 'paid' then p_effective_date end
   where id = invoice_row.id;
end;
$$;

revoke all on function public.update_books_invoice_status(uuid, text, date) from public, anon;
grant execute on function public.update_books_invoice_status(uuid, text, date) to authenticated;

drop function if exists public.get_books_currency_totals(uuid);

create function public.get_books_currency_totals(target_organization_id uuid)
returns table (
  currency_code char(3),
  invoice_total numeric,
  income numeric,
  expenses numeric,
  net_result numeric,
  tax_total numeric,
  receivables numeric,
  assets numeric,
  liabilities numeric,
  equity numeric,
  payables numeric
)
language plpgsql
stable
security definer
set search_path = pg_catalog, public
as $$
begin
  if auth.uid() is null or not exists (
    select 1
    from public.books_organizations organization
    where organization.id = target_organization_id
      and (
        organization.owner_id = auth.uid()
        or exists (
          select 1
          from public.books_memberships membership
          where membership.organization_id = organization.id
            and membership.user_id = auth.uid()
        )
      )
  ) then
    raise exception 'Not authorized for this Books organization' using errcode = '42501';
  end if;

  return query
  with invoice_totals as (
    select invoice.currency_code::char(3) as currency_code,
      sum(invoice.total) filter (where invoice.status <> 'void') as invoice_total,
      sum(invoice.subtotal) filter (where invoice.status in ('sent', 'overdue', 'paid')) as income,
      sum(invoice.tax_amount + invoice.other_charges) filter (where invoice.status <> 'void') as tax_total,
      sum(invoice.total) filter (where invoice.status in ('sent', 'overdue')) as receivables
    from public.books_invoices invoice
    where invoice.organization_id = target_organization_id
    group by invoice.currency_code
  ), expense_totals as (
    select expense.currency_code::char(3) as currency_code,
      sum(expense.amount + case when expense.vat_recoverable then 0 else expense.tax_amount end) as expenses
    from public.books_expenses expense
    where expense.organization_id = target_organization_id
      and expense.payment_status <> 'refunded'
    group by expense.currency_code
  ), payable_totals as (
    select expense.currency_code::char(3) as currency_code,
      sum(expense.amount + expense.tax_amount) as payables
    from public.books_expenses expense
    where expense.organization_id = target_organization_id
      and expense.payment_status = 'unpaid'
    group by expense.currency_code
  ), ledger_totals as (
    select journal_line.currency_code::char(3) as currency_code,
      sum(journal_line.credit - journal_line.debit) filter (where account.type = 'income') as income,
      sum(journal_line.debit - journal_line.credit) filter (where account.type = 'expense') as expenses,
      sum(journal_line.debit - journal_line.credit) filter (where account.type = 'asset') as assets,
      sum(journal_line.credit - journal_line.debit) filter (where account.type = 'liability') as liabilities,
      sum(journal_line.credit - journal_line.debit) filter (where account.type = 'equity') as equity
    from public.books_journal_lines journal_line
    join public.books_journal_transactions journal_transaction
      on journal_transaction.id = journal_line.transaction_id
    join public.books_accounts account on account.id = journal_line.account_id
    where journal_transaction.organization_id = target_organization_id
    group by journal_line.currency_code
  ), currencies as (
    select invoice_totals.currency_code from invoice_totals
    union
    select expense_totals.currency_code from expense_totals
    union
    select payable_totals.currency_code from payable_totals
    union
    select ledger_totals.currency_code from ledger_totals
  ), base_currency as (
    select organization.base_currency::char(3) as currency_code
    from public.books_organizations organization
    where organization.id = target_organization_id
  )
  select currencies.currency_code,
    coalesce(invoice_totals.invoice_total, 0),
    coalesce(invoice_totals.income, 0),
    coalesce(expense_totals.expenses, 0),
    coalesce(invoice_totals.income, 0) - coalesce(expense_totals.expenses, 0),
    coalesce(invoice_totals.tax_total, 0),
    coalesce(invoice_totals.receivables, 0),
    coalesce(ledger_totals.assets, 0),
    coalesce(ledger_totals.liabilities, 0),
    coalesce(ledger_totals.equity, 0) + coalesce(invoice_totals.income, 0) - coalesce(expense_totals.expenses, 0),
    coalesce(payable_totals.payables, 0)
  from currencies
  left join invoice_totals
    on invoice_totals.currency_code = currencies.currency_code
  left join expense_totals
    on expense_totals.currency_code = currencies.currency_code
  left join payable_totals
    on payable_totals.currency_code = currencies.currency_code
  left join ledger_totals
    on ledger_totals.currency_code = currencies.currency_code

  union all

  select base_currency.currency_code, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
  from base_currency
  where not exists (select 1 from currencies)
  order by 1;
end;
$$;

revoke all on function public.get_books_currency_totals(uuid) from public, anon, authenticated;
grant execute on function public.get_books_currency_totals(uuid) to authenticated;

notify pgrst, 'reload schema';
