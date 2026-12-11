-- =====================================================================
-- Comercial Pro — migration 2026-12-11: Clientes + Financeiro + fiado
-- =====================================================================
-- Idempotente: pode rodar de novo sem duplicar nada (colunas/índices
-- "if not exists", constraints conferidas, funções create or replace,
-- policies drop if exists).
--
-- O que muda:
-- - customers ganha document_type, whatsapp, address, notes,
--   birth_date e credit_limit_cents (limite de fiado; null = sem
--   limite definido).
-- - financial_entries ganha customer_id/sale_id (fiado), payment_method
--   (forma da baixa) e cancel_reason.
-- - Escrita de clientes/lançamentos só por RPCs novas (save_customer,
--   delete_customer, save_financial_entry, settle_financial_entry,
--   unsettle_financial_entry, cancel_financial_entry), com papel e
--   auditoria em operation_history. Policies de escrita direta removidas.
-- - Forma de pagamento 'fiado' no PDV: padrão DESATIVADO nas settings
--   (crédito ao cliente); finalize_sale exige cliente cadastrado e
--   ativo, respeita o limite de crédito e gera a conta a receber
--   'Venda fiada'. O fiado não entra no dinheiro esperado da gaveta.
-- - cancel_sale cancela a conta a receber pendente do fiado e bloqueia
--   se ela já foi recebida.
-- - update_company_settings aceita a chave 'fiado' (ausente = false).
--
-- Antes desta migration o app novo degrada com aviso claro (listas
-- visíveis, gravações recusadas com mensagem) e a venda fiada é
-- recusada pelo banco. Nenhum dado existente é apagado ou alterado.

-- Clientes completos: tipo de documento, WhatsApp, endereço,
-- observações, nascimento e limite de fiado (null = sem limite
-- definido).
alter table public.customers
  add column if not exists document_type text;
alter table public.customers
  add column if not exists whatsapp text;
alter table public.customers
  add column if not exists address jsonb;
alter table public.customers
  add column if not exists notes text;
alter table public.customers
  add column if not exists birth_date date;
alter table public.customers
  add column if not exists credit_limit_cents bigint;

do $$
begin
  if not exists (select 1 from pg_constraint
                 where conname = 'customers_document_type_check') then
    alter table public.customers
      add constraint customers_document_type_check
      check (document_type is null
             or document_type in ('cpf', 'cnpj'));
  end if;
  if not exists (select 1 from pg_constraint
                 where conname = 'customers_credit_limit_check') then
    alter table public.customers
      add constraint customers_credit_limit_check
      check (credit_limit_cents is null or credit_limit_cents >= 0);
  end if;
end;
$$;

-- Financeiro: vínculo com cliente/venda (fiado), forma de pagamento
-- da baixa e motivo de cancelamento.
alter table public.financial_entries
  add column if not exists customer_id uuid
    references public.customers (id) on delete set null;
alter table public.financial_entries
  add column if not exists sale_id uuid
    references public.sales (id) on delete set null;
alter table public.financial_entries
  add column if not exists payment_method text;
alter table public.financial_entries
  add column if not exists cancel_reason text;

do $$
begin
  if not exists (select 1 from pg_constraint
                 where conname = 'financial_entries_payment_method_check') then
    alter table public.financial_entries
      add constraint financial_entries_payment_method_check
      check (payment_method is null or payment_method in (
        'dinheiro', 'pix', 'cartao_debito', 'cartao_credito',
        'transferencia', 'boleto', 'outro'));
  end if;
end;
$$;

create index if not exists financial_entries_customer_idx
  on public.financial_entries (company_id, customer_id, status);
create index if not exists financial_entries_sale_idx
  on public.financial_entries (company_id, sale_id);

-- Escrita de clientes e lançamentos somente pelas RPCs (save_customer,
-- delete_customer, save_financial_entry, settle_financial_entry,
-- unsettle_financial_entry, cancel_financial_entry), que conferem o
-- papel e auditam. Leitura continua de membros (policies _select).
drop policy if exists customers_write on public.customers;
drop policy if exists financial_entries_write on public.financial_entries;

-- Valor em centavos como texto 'R$ 1.234,56' sem depender de locale
-- (sem separador de milhar: 'R$ 1234,56'). Usado nas mensagens de
-- limite de fiado.
create or replace function public.format_brl(p_cents bigint)
returns text
language sql immutable
as $$
  select (case when coalesce(p_cents, 0) < 0 then '-R$ ' else 'R$ ' end)
    || (abs(coalesce(p_cents, 0)) / 100)::text
    || ',' || lpad((abs(coalesce(p_cents, 0)) % 100)::text, 2, '0');
$$;

create or replace function public.payment_method_label(p_method text)
returns text
language sql immutable
as $$
  select case p_method
    when 'dinheiro' then 'Dinheiro'
    when 'pix' then 'PIX'
    when 'cartao_debito' then 'Cartão de débito'
    when 'cartao_credito' then 'Cartão de crédito'
    when 'transferencia' then 'Transferência'
    when 'boleto' then 'Boleto'
    when 'outro' then 'Outros'
    when 'fiado' then 'Fiado'
    when 'cartao' then 'Cartão'
    else coalesce(p_method, 'desconhecida')
  end;
$$;

create or replace function public.update_company_settings(
  p_company_id uuid,
  p_payment_methods jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_methods text[] := array[
    'dinheiro', 'pix', 'cartao_debito', 'cartao_credito',
    'transferencia', 'outro', 'fiado'];
  v_method text;
  v_key text;
  v_normalized jsonb := '{}'::jsonb;
  v_any_active boolean := false;
  v_settings jsonb;
begin
  if not public.has_company_role(
       p_company_id, array['dono', 'administrador']) then
    raise exception 'Somente o dono ou administrador pode alterar as formas de pagamento.';
  end if;
  if p_payment_methods is null
     or jsonb_typeof(p_payment_methods) <> 'object' then
    raise exception 'Informe as formas de pagamento aceitas no PDV.';
  end if;
  for v_key in select jsonb_object_keys(p_payment_methods)
  loop
    if not (v_key = any (v_methods)) then
      raise exception 'Forma de pagamento desconhecida: %.', v_key;
    end if;
    if jsonb_typeof(p_payment_methods -> v_key) <> 'boolean' then
      raise exception 'A forma de pagamento % precisa estar ativa ou desativada.',
        public.payment_method_label(v_key);
    end if;
  end loop;
  foreach v_method in array v_methods
  loop
    -- Fiado é crédito ao cliente: chave ausente = DESATIVADO.
    -- As demais formas: chave ausente = ativa (comportamento atual).
    v_normalized := jsonb_set(
      v_normalized, array[v_method],
      to_jsonb(coalesce((p_payment_methods ->> v_method)::boolean,
                        v_method <> 'fiado')));
    if coalesce((p_payment_methods ->> v_method)::boolean,
                v_method <> 'fiado') then
      v_any_active := true;
    end if;
  end loop;
  if not v_any_active then
    raise exception 'Pelo menos uma forma de pagamento precisa ficar ativa, senão o PDV não consegue vender.';
  end if;

  update public.companies
  set settings = coalesce(settings, '{}'::jsonb)
                 || jsonb_build_object('paymentMethods', v_normalized)
  where id = p_company_id
  returning settings into v_settings;
  if not found then
    raise exception 'Empresa não encontrada.';
  end if;
  return v_settings;
end;
$$;

-- ---------------------------------------------------------------------
-- RPCs — clientes
-- ---------------------------------------------------------------------
-- Escrita de clientes somente por estas RPCs (a policy de escrita
-- direta foi removida): criar dono/administrador/gerente/caixa
-- (cadastro rápido no PDV), editar e excluir
-- dono/administrador/gerente. Leitura continua de membros (RLS).
-- p_data: {name, documentType?, document?, phone?, whatsapp?,
-- email?, address?, notes?, birthDate?, creditLimitCents?, active}.
-- Documento gravado só com dígitos; creditLimitCents null = sem
-- limite de fiado definido. Retorna o cliente (jsonb snake_case).

create or replace function public.save_customer(
  p_company_id uuid,
  p_customer_id uuid,
  p_data jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_name text := nullif(trim(coalesce(p_data ->> 'name', '')), '');
  v_document text := nullif(
    regexp_replace(coalesce(p_data ->> 'document', ''), '\D', '', 'g'),
    '');
  v_document_type text := nullif(trim(coalesce(
    p_data ->> 'documentType', '')), '');
  v_credit_limit bigint;
  v_birth_date date;
  v_customer public.customers%rowtype;
begin
  if p_customer_id is null then
    if not public.has_company_role(
         p_company_id,
         array['dono', 'administrador', 'gerente', 'caixa']) then
      raise exception 'Seu papel não pode cadastrar clientes nesta empresa.';
    end if;
  else
    if not public.has_company_role(
         p_company_id, array['dono', 'administrador', 'gerente']) then
      raise exception 'Editar cliente é papel de dono, administrador ou gerente.';
    end if;
  end if;
  if v_name is null then
    raise exception 'Informe o nome do cliente.';
  end if;
  if v_document is not null then
    v_document_type := coalesce(v_document_type,
      case length(v_document) when 14 then 'cnpj' else 'cpf' end);
    if v_document_type not in ('cpf', 'cnpj')
       or (v_document_type = 'cpf' and length(v_document) <> 11)
       or (v_document_type = 'cnpj' and length(v_document) <> 14) then
      raise exception 'Documento inválido: CPF tem 11 dígitos e CNPJ tem 14. Confira o documento do cliente.';
    end if;
  else
    v_document_type := null;
  end if;
  if nullif(p_data ->> 'creditLimitCents', '') is not null then
    v_credit_limit := (p_data ->> 'creditLimitCents')::bigint;
    if v_credit_limit < 0 then
      raise exception 'O limite de fiado não pode ser negativo.';
    end if;
  end if;
  if nullif(p_data ->> 'birthDate', '') is not null then
    v_birth_date := (p_data ->> 'birthDate')::date;
    if v_birth_date > current_date then
      raise exception 'A data de nascimento não pode ser no futuro.';
    end if;
  end if;

  if p_customer_id is null then
    insert into public.customers (
      company_id, name, document_type, document, phone, whatsapp,
      email, address, notes, birth_date, credit_limit_cents, active)
    values (
      p_company_id, v_name, v_document_type, v_document,
      nullif(trim(coalesce(p_data ->> 'phone', '')), ''),
      nullif(trim(coalesce(p_data ->> 'whatsapp', '')), ''),
      nullif(trim(coalesce(p_data ->> 'email', '')), ''),
      case when jsonb_typeof(p_data -> 'address') = 'object'
           then p_data -> 'address' end,
      nullif(trim(coalesce(p_data ->> 'notes', '')), ''),
      v_birth_date, v_credit_limit,
      coalesce((p_data ->> 'active')::boolean, true))
    returning * into v_customer;
  else
    update public.customers set
      name = v_name,
      document_type = v_document_type,
      document = v_document,
      phone = nullif(trim(coalesce(p_data ->> 'phone', '')), ''),
      whatsapp = nullif(trim(coalesce(p_data ->> 'whatsapp', '')), ''),
      email = nullif(trim(coalesce(p_data ->> 'email', '')), ''),
      address = case when jsonb_typeof(p_data -> 'address') = 'object'
                     then p_data -> 'address' end,
      notes = nullif(trim(coalesce(p_data ->> 'notes', '')), ''),
      birth_date = v_birth_date,
      credit_limit_cents = v_credit_limit,
      active = coalesce((p_data ->> 'active')::boolean, true)
    where id = p_customer_id and company_id = p_company_id
    returning * into v_customer;
    if not found then
      raise exception 'Cliente não encontrado nesta empresa.';
    end if;
  end if;
  return to_jsonb(v_customer);
end;
$$;

-- Exclui cliente sem histórico. Com vendas ou contas a receber,
-- recusa e orienta inativar (o histórico financeiro não pode sumir).
create or replace function public.delete_customer(
  p_company_id uuid,
  p_customer_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_customer public.customers%rowtype;
begin
  if not public.has_company_role(
       p_company_id, array['dono', 'administrador', 'gerente']) then
    raise exception 'Excluir cliente é papel de dono, administrador ou gerente.';
  end if;
  select * into v_customer from public.customers
  where id = p_customer_id and company_id = p_company_id
  for update;
  if not found then
    raise exception 'Cliente não encontrado nesta empresa.';
  end if;
  if exists (select 1 from public.sales
             where company_id = p_company_id
               and customer_id = p_customer_id)
     or exists (select 1 from public.financial_entries
                where company_id = p_company_id
                  and customer_id = p_customer_id) then
    raise exception 'O cliente % tem vendas ou contas a receber e não pode ser excluído. Inative o cliente para ele sair das buscas sem perder o histórico.',
      v_customer.name;
  end if;
  delete from public.customers where id = p_customer_id;
  return jsonb_build_object('deleted', true);
end;
$$;

-- ---------------------------------------------------------------------
-- RPCs — financeiro
-- ---------------------------------------------------------------------
-- Escrita de financial_entries somente por estas RPCs (a policy de
-- escrita direta foi removida), com auditoria em operation_history
-- na mesma transação. Papel: dono/administrador/gerente.
-- Lançamento vinculado (compra ou venda fiada): baixar e desfazer a
-- baixa pode; editar valor/vencimento e cancelar NÃO — o ajuste é
-- na origem (cancelar a compra ou a venda), para estoque e
-- histórico continuarem coerentes.

-- Cria lançamento manual (com recorrência mensal opcional) ou edita
-- lançamento manual pendente. p_entry_id é gerado pelo cliente:
-- repetir a criação com o mesmo ID devolve o já gravado
-- (already_existed) sem duplicar a recorrência. p_data: {editing,
-- type, category, description?, amountCents, dueDate, branchId?,
-- settled?, paidAt?, paymentMethod?, recurrenceMonths?}.
-- Recorrência: N lançamentos pendentes, vencimento mensal a partir
-- da data original (31/01 -> 28/02 -> 31/03), independentes depois.
-- Retorna {entries: [...], already_existed}.
create or replace function public.save_financial_entry(
  p_company_id uuid,
  p_entry_id uuid,
  p_data jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_editing boolean := coalesce((p_data ->> 'editing')::boolean, false);
  v_type text := p_data ->> 'type';
  v_category text := nullif(trim(coalesce(p_data ->> 'category', '')), '');
  v_description text := nullif(trim(coalesce(
    p_data ->> 'description', '')), '');
  v_amount bigint;
  v_due timestamptz;
  v_branch_id uuid := nullif(p_data ->> 'branchId', '')::uuid;
  v_settled boolean := coalesce((p_data ->> 'settled')::boolean, false);
  v_paid_at timestamptz;
  v_method text := nullif(trim(coalesce(
    p_data ->> 'paymentMethod', '')), '');
  v_recurrence integer := coalesce(
    nullif(p_data ->> 'recurrenceMonths', '')::integer, 1);
  v_existing public.financial_entries%rowtype;
  v_entry public.financial_entries%rowtype;
  v_entries jsonb := '[]'::jsonb;
  v_i integer;
begin
  if not public.has_company_role(
       p_company_id, array['dono', 'administrador', 'gerente']) then
    raise exception 'Lançar no financeiro é papel de dono, administrador ou gerente.';
  end if;
  if v_type not in ('receita', 'despesa') then
    raise exception 'Tipo de lançamento inválido: use receita ou despesa.';
  end if;
  if v_category is null then
    raise exception 'Informe a categoria do lançamento.';
  end if;
  v_amount := nullif(p_data ->> 'amountCents', '')::bigint;
  if v_amount is null or v_amount <= 0 then
    raise exception 'Informe um valor maior que zero.';
  end if;
  v_due := nullif(p_data ->> 'dueDate', '')::timestamptz;
  if v_due is null then
    raise exception 'Informe o vencimento do lançamento.';
  end if;
  if v_branch_id is not null and not exists (
       select 1 from public.branches
       where id = v_branch_id and company_id = p_company_id) then
    raise exception 'Filial não encontrada nesta empresa.';
  end if;
  if v_method is not null and v_method not in (
       'dinheiro', 'pix', 'cartao_debito', 'cartao_credito',
       'transferencia', 'boleto', 'outro') then
    raise exception 'Forma de pagamento inválida para o lançamento: %.',
      public.payment_method_label(v_method);
  end if;
  if v_recurrence < 1 or v_recurrence > 60 then
    raise exception 'A recorrência mensal precisa ser de 1 a 60 meses.';
  end if;
  if v_recurrence > 1 and v_settled then
    raise exception 'Recorrência é só para lançamento pendente. Lance já baixado sem recorrência ou recorrente como pendente.';
  end if;

  if v_editing then
    select * into v_entry from public.financial_entries
    where id = p_entry_id and company_id = p_company_id
    for update;
    if not found then
      raise exception 'Lançamento não encontrado nesta empresa.';
    end if;
    if v_entry.purchase_id is not null
       or v_entry.supplier_id is not null
       or v_entry.sale_id is not null
       or v_entry.customer_id is not null then
      raise exception 'Este lançamento veio de uma compra ou de uma venda fiada: valor e vencimento se ajustam na origem (cancelar a compra ou a venda). Aqui você pode baixar ou desfazer a baixa.';
    end if;
    if v_entry.status <> 'pendente' then
      raise exception 'Só lançamento pendente pode ser editado. Desfaça a baixa antes de editar.';
    end if;
    update public.financial_entries set
      type = v_type,
      category = v_category,
      description = v_description,
      amount_cents = v_amount,
      due_date = v_due,
      branch_id = v_branch_id
    where id = p_entry_id
    returning * into v_entry;
    insert into public.operation_history (
      company_id, action, branch_id, amount_cents, description,
      user_id, user_name)
    values (
      p_company_id, 'lancamento_financeiro', v_branch_id, v_amount,
      'Lançamento manual editado: ' || v_category || ' de '
        || public.format_brl(v_amount) || ', vencimento '
        || to_char(v_due, 'DD/MM/YYYY') || '.',
      auth.uid(), public.current_user_name());
    return jsonb_build_object(
      'entries', jsonb_build_array(to_jsonb(v_entry)),
      'already_existed', false);
  end if;

  -- Idempotência da criação (inclusive da recorrência inteira).
  select * into v_existing from public.financial_entries
  where id = p_entry_id;
  if found then
    if v_existing.company_id <> p_company_id then
      raise exception 'Identificador de lançamento já usado em outra empresa.';
    end if;
    return jsonb_build_object(
      'entries', jsonb_build_array(to_jsonb(v_existing)),
      'already_existed', true);
  end if;

  v_paid_at := case when v_settled
    then coalesce(nullif(p_data ->> 'paidAt', '')::timestamptz, now())
    end;
  for v_i in 0 .. v_recurrence - 1 loop
    insert into public.financial_entries (
      id, company_id, type, category, description, amount_cents,
      due_date, paid_at, status, branch_id, payment_method)
    values (
      case when v_i = 0 then p_entry_id else gen_random_uuid() end,
      p_company_id, v_type, v_category, v_description, v_amount,
      v_due + (v_i || ' months')::interval,
      v_paid_at,
      case when v_settled
           then case when v_type = 'despesa' then 'pago'
                     else 'recebido' end
           else 'pendente' end,
      v_branch_id,
      case when v_settled then v_method end)
    returning * into v_entry;
    v_entries := v_entries || to_jsonb(v_entry);
  end loop;

  insert into public.operation_history (
    company_id, action, branch_id, amount_cents, description,
    user_id, user_name)
  values (
    p_company_id, 'lancamento_financeiro', v_branch_id,
    v_amount * v_recurrence,
    'Lançamento manual criado: ' || v_category || ' de '
      || public.format_brl(v_amount)
      || case when v_recurrence > 1
              then ' × ' || v_recurrence || ' meses'
              else '' end
      || ', vencimento ' || to_char(v_due, 'DD/MM/YYYY')
      || case when v_settled then ' (já baixado).' else '.' end,
    auth.uid(), public.current_user_name());
  return jsonb_build_object(
    'entries', v_entries, 'already_existed', false);
end;
$$;

-- Baixa o lançamento (pendente -> pago/recebido) com data e forma de
-- pagamento opcional. Vale para conta de compra e de fiado.
-- Idempotente: já baixado devolve already_settled = true.
create or replace function public.settle_financial_entry(
  p_company_id uuid,
  p_entry_id uuid,
  p_paid_at timestamptz,
  p_payment_method text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_entry public.financial_entries%rowtype;
  v_method text := nullif(trim(coalesce(p_payment_method, '')), '');
begin
  if not public.has_company_role(
       p_company_id, array['dono', 'administrador', 'gerente']) then
    raise exception 'Baixar lançamento é papel de dono, administrador ou gerente.';
  end if;
  if v_method is not null and v_method not in (
       'dinheiro', 'pix', 'cartao_debito', 'cartao_credito',
       'transferencia', 'boleto', 'outro') then
    raise exception 'Forma de pagamento inválida para a baixa: %.',
      public.payment_method_label(v_method);
  end if;
  select * into v_entry from public.financial_entries
  where id = p_entry_id and company_id = p_company_id
  for update;
  if not found then
    raise exception 'Lançamento não encontrado nesta empresa.';
  end if;
  if v_entry.status = 'cancelado' then
    raise exception 'Este lançamento está cancelado e não pode ser baixado.';
  end if;
  if v_entry.status in ('pago', 'recebido') then
    return to_jsonb(v_entry)
      || jsonb_build_object('already_settled', true);
  end if;
  update public.financial_entries set
    status = case when type = 'despesa' then 'pago' else 'recebido' end,
    paid_at = coalesce(p_paid_at, now()),
    payment_method = v_method
  where id = p_entry_id
  returning * into v_entry;
  insert into public.operation_history (
    company_id, action, branch_id, sale_id, amount_cents, description,
    user_id, user_name)
  values (
    p_company_id, 'baixa_financeiro', v_entry.branch_id,
    v_entry.sale_id, v_entry.amount_cents,
    'Baixa de ' || v_entry.category || ' de '
      || public.format_brl(v_entry.amount_cents) || ' ('
      || case when v_entry.type = 'despesa' then 'pago' else 'recebido' end
      || ' em ' || to_char(v_entry.paid_at, 'DD/MM/YYYY')
      || case when v_method is not null
              then ', ' || public.payment_method_label(v_method)
              else '' end
      || ').',
    auth.uid(), public.current_user_name());
  return to_jsonb(v_entry)
    || jsonb_build_object('already_settled', false);
end;
$$;

-- Desfaz a baixa (pago/recebido -> pendente, mesmo vencimento).
-- Idempotente: já pendente devolve o lançamento como está.
create or replace function public.unsettle_financial_entry(
  p_company_id uuid,
  p_entry_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_entry public.financial_entries%rowtype;
begin
  if not public.has_company_role(
       p_company_id, array['dono', 'administrador', 'gerente']) then
    raise exception 'Desfazer baixa é papel de dono, administrador ou gerente.';
  end if;
  select * into v_entry from public.financial_entries
  where id = p_entry_id and company_id = p_company_id
  for update;
  if not found then
    raise exception 'Lançamento não encontrado nesta empresa.';
  end if;
  if v_entry.status = 'cancelado' then
    raise exception 'Este lançamento está cancelado; não há baixa para desfazer.';
  end if;
  if v_entry.status = 'pendente' then
    return to_jsonb(v_entry);
  end if;
  update public.financial_entries set
    status = 'pendente',
    paid_at = null,
    payment_method = null
  where id = p_entry_id
  returning * into v_entry;
  insert into public.operation_history (
    company_id, action, branch_id, sale_id, amount_cents, description,
    user_id, user_name)
  values (
    p_company_id, 'baixa_financeiro', v_entry.branch_id,
    v_entry.sale_id, v_entry.amount_cents,
    'Baixa desfeita: ' || v_entry.category || ' de '
      || public.format_brl(v_entry.amount_cents)
      || ' voltou a pendente (vencimento '
      || to_char(v_entry.due_date, 'DD/MM/YYYY') || ').',
    auth.uid(), public.current_user_name());
  return to_jsonb(v_entry);
end;
$$;

-- Cancela lançamento manual pendente com motivo (sai dos
-- indicadores, fica no histórico). Vinculado (compra/fiado) não
-- cancela aqui: o ajuste é na origem. Já baixado: desfazer a baixa
-- antes. Idempotente: já cancelado devolve como está.
create or replace function public.cancel_financial_entry(
  p_company_id uuid,
  p_entry_id uuid,
  p_reason text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_entry public.financial_entries%rowtype;
begin
  if not public.has_company_role(
       p_company_id, array['dono', 'administrador', 'gerente']) then
    raise exception 'Cancelar lançamento é papel de dono, administrador ou gerente.';
  end if;
  if coalesce(trim(coalesce(p_reason, '')), '') = '' then
    raise exception 'Informe o motivo do cancelamento.';
  end if;
  select * into v_entry from public.financial_entries
  where id = p_entry_id and company_id = p_company_id
  for update;
  if not found then
    raise exception 'Lançamento não encontrado nesta empresa.';
  end if;
  if v_entry.status = 'cancelado' then
    return to_jsonb(v_entry);
  end if;
  if v_entry.status in ('pago', 'recebido') then
    raise exception 'Este lançamento já foi baixado. Desfaça a baixa antes de cancelar.';
  end if;
  if v_entry.purchase_id is not null
     or v_entry.supplier_id is not null
     or v_entry.sale_id is not null
     or v_entry.customer_id is not null then
    raise exception 'Este lançamento veio de uma compra ou de uma venda fiada e não cancela pelo Financeiro: cancele a compra ou a venda na origem.';
  end if;
  update public.financial_entries set
    status = 'cancelado',
    cancel_reason = trim(p_reason)
  where id = p_entry_id
  returning * into v_entry;
  insert into public.operation_history (
    company_id, action, branch_id, sale_id, amount_cents, description,
    user_id, user_name)
  values (
    p_company_id, 'cancelamento_financeiro', v_entry.branch_id,
    v_entry.sale_id, v_entry.amount_cents,
    'Lançamento cancelado: ' || v_entry.category || ' de '
      || public.format_brl(v_entry.amount_cents) || ' — '
      || trim(p_reason),
    auth.uid(), public.current_user_name());
  return to_jsonb(v_entry);
end;
$$;

create or replace function public.finalize_sale(
  p_company_id uuid,
  p_branch_id uuid,
  p_session_id uuid,
  p_sale_id uuid,
  p_items jsonb,
  p_discount_cents bigint,
  p_payments jsonb,
  p_customer_id uuid,
  p_customer_name text,
  p_customer_document text,
  p_allow_out_of_stock boolean)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_role text := public.company_role(p_company_id);
  v_existing public.sales%rowtype;
  v_session public.cash_sessions%rowtype;
  v_item jsonb;
  v_product public.products%rowtype;
  v_quantity numeric;
  v_subtotal bigint := 0;
  v_cost_total bigint := 0;
  v_discount bigint;
  v_total bigint;
  v_discount_percent numeric;
  v_items_snapshot jsonb := '[]'::jsonb;
  v_product_ids uuid[] := '{}';
  v_without_stock text[] := '{}';
  v_payment jsonb;
  v_payments jsonb := '[]'::jsonb;
  v_paid bigint := 0;
  v_change bigint := 0;
  v_primary_method text;
  v_primary_amount bigint := -1;
  v_totals jsonb;
  v_cash_sales bigint := 0;
  v_settings jsonb;
  v_method text;
  v_fiado_cents bigint := 0;
  v_fiado_due timestamptz;
  v_customer public.customers%rowtype;
  v_open_receivable bigint := 0;
begin
  if v_role is null or v_role not in ('dono', 'administrador', 'gerente', 'caixa') then
    raise exception 'Seu papel não opera o PDV/caixa.';
  end if;
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'O carrinho está vazio.';
  end if;

  select * into v_existing from public.sales where id = p_sale_id;
  if found then
    if v_existing.company_id <> p_company_id then
      raise exception 'Identificador de venda já usado em outra empresa.';
    end if;
    select coalesce(sum((pay ->> 'changeCents')::bigint), 0) into v_change
    from jsonb_array_elements(v_existing.payments) pay;
    return jsonb_build_object(
      'saleId', p_sale_id,
      'totalCents', v_existing.total_cents,
      'changeCents', v_change,
      'alreadyExisted', true);
  end if;

  select * into v_session from public.cash_sessions
  where id = p_session_id and company_id = p_company_id
  for update;
  if not found then
    raise exception 'Caixa não encontrado. Abra o caixa da filial para continuar.';
  end if;
  if v_session.status <> 'aberta' then
    raise exception 'Este caixa já foi fechado. Abra um novo caixa para continuar.';
  end if;
  if v_session.branch_id <> p_branch_id then
    raise exception 'O caixa aberto é de outra filial. Selecione a filial correta.';
  end if;

  -- Preço/custo/estoque vêm do produto atual, não da tela.
  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_quantity := (v_item ->> 'quantity')::numeric;
    if v_quantity is null or v_quantity <= 0 then
      raise exception 'Quantidade inválida no carrinho.';
    end if;
    select * into v_product from public.products
    where id = (v_item ->> 'productId')::uuid and company_id = p_company_id
    for update;
    if not found then
      raise exception 'Produto não encontrado. Atualize a lista e tente de novo.';
    end if;
    if not v_product.active then
      raise exception 'Produto inativo não pode ser vendido: %.', v_product.name;
    end if;
    if v_product.branch_id is not null and v_product.branch_id <> p_branch_id then
      raise exception 'Produto de outra filial: %.', v_product.name;
    end if;
    if v_quantity > v_product.stock_qty + 0.000000001 then
      v_without_stock := v_without_stock || v_product.name;
    end if;
    v_subtotal := v_subtotal + round(v_quantity * v_product.price_cents)::bigint;
    v_cost_total := v_cost_total + round(v_quantity * v_product.cost_cents)::bigint;
    v_items_snapshot := v_items_snapshot || jsonb_build_object(
      'productId', v_product.id,
      'name', v_product.name,
      'category', v_product.category,
      'quantity', v_quantity,
      'unitPriceCents', v_product.price_cents,
      'unitCostCents', v_product.cost_cents);
    if not (v_product.id = any (v_product_ids)) then
      v_product_ids := v_product_ids || v_product.id;
    end if;
    -- Baixa imediata: itens repetidos do mesmo produto enxergam o
    -- estoque já reduzido na checagem seguinte.
    update public.products
    set stock_qty = round(stock_qty - v_quantity, 3)
    where id = v_product.id;
  end loop;

  if array_length(v_without_stock, 1) is not null then
    if not coalesce(p_allow_out_of_stock, false) then
      raise exception 'Estoque insuficiente: %. Ajuste a quantidade ou peça autorização de um gerente para vender sem estoque.',
        array_to_string(v_without_stock, ', ');
    end if;
    if v_role not in ('dono', 'administrador', 'gerente') then
      raise exception 'Vender sem estoque só com autorização de gerente, administrador ou dono.';
    end if;
  end if;

  v_discount := least(greatest(coalesce(p_discount_cents, 0), 0), v_subtotal);
  if v_role = 'caixa' and v_discount > floor(v_subtotal * 5 / 100.0) then
    raise exception 'Caixa pode dar desconto de até 5%% do subtotal. Acima disso, um gerente, administrador ou dono precisa autorizar (entrar com o papel dele).';
  end if;
  v_total := v_subtotal - v_discount;
  v_discount_percent := case when v_subtotal > 0
    then round((v_discount::numeric / v_subtotal) * 100, 2) else 0 end;

  -- Pagamentos: pelo menos um, valores positivos, soma = total e, em
  -- dinheiro, recebido >= aplicado (troco).
  if p_payments is null or jsonb_array_length(p_payments) = 0 then
    raise exception 'Informe a forma de pagamento.';
  end if;
  -- Formas aceitas pela empresa (Configurações, settings.
  -- paymentMethods): sem configuração, todas ativas; só `false`
  -- explícito desativa. Vale para vendas novas — repetir uma venda
  -- já gravada devolve a existente acima, sem revalidar, e o
  -- legado `cartao` de vendas antigas não é afetado (não é
  -- aceito em venda nova).
  select settings into v_settings from public.companies
  where id = p_company_id;
  for v_payment in select * from jsonb_array_elements(p_payments)
  loop
    v_method := v_payment ->> 'method';
    if v_method is null or v_method not in (
         'dinheiro', 'pix', 'cartao_debito', 'cartao_credito',
         'transferencia', 'outro', 'fiado') then
      raise exception 'Forma de pagamento inválida para uma venda nova: %. Use dinheiro, PIX, cartão de débito, cartão de crédito, transferência, outros ou fiado.',
        public.payment_method_label(v_method);
    end if;
    -- Fiado só vale com `true` explícito nas settings (padrão
    -- desativado, por ser crédito); as demais formas valem sem
    -- configuração e só `false` explícito desativa.
    if case when v_method = 'fiado'
            then coalesce(v_settings -> 'paymentMethods' ->> v_method,
                          'false')
            else coalesce(v_settings -> 'paymentMethods' ->> v_method,
                          'true')
       end = 'false' then
      raise exception 'A forma de pagamento % está desativada para esta empresa. Ative em Configurações ou escolha outra forma.',
        public.payment_method_label(v_method);
    end if;
    if coalesce((v_payment ->> 'amountCents')::bigint, 0) <= 0 then
      raise exception 'Cada forma de pagamento precisa de um valor maior que zero.';
    end if;
    if v_payment ->> 'method' = 'dinheiro'
       and nullif(v_payment ->> 'receivedCents', '') is not null
       and (v_payment ->> 'receivedCents')::bigint
           < (v_payment ->> 'amountCents')::bigint then
      raise exception 'O valor recebido em dinheiro é menor que o valor a pagar em dinheiro.';
    end if;
    v_paid := v_paid + (v_payment ->> 'amountCents')::bigint;
    if v_method = 'fiado' then
      v_fiado_cents := v_fiado_cents
        + (v_payment ->> 'amountCents')::bigint;
      if nullif(v_payment ->> 'dueDate', '') is not null then
        v_fiado_due := (v_payment ->> 'dueDate')::timestamptz;
      end if;
    end if;
    v_change := v_change + case
      when v_payment ->> 'method' = 'dinheiro'
      then greatest(coalesce((v_payment ->> 'receivedCents')::bigint,
                             (v_payment ->> 'amountCents')::bigint)
                    - (v_payment ->> 'amountCents')::bigint, 0)
      else 0 end;
    if (v_payment ->> 'amountCents')::bigint > v_primary_amount then
      v_primary_amount := (v_payment ->> 'amountCents')::bigint;
      v_primary_method := v_payment ->> 'method';
    end if;
    v_payments := v_payments || jsonb_build_object(
      'method', v_payment ->> 'method',
      'amountCents', (v_payment ->> 'amountCents')::bigint,
      'receivedCents', case
        when v_payment ->> 'method' = 'dinheiro'
             and nullif(v_payment ->> 'receivedCents', '') is not null
        then (v_payment ->> 'receivedCents')::bigint end,
      'changeCents', case
        when v_payment ->> 'method' = 'dinheiro'
             and nullif(v_payment ->> 'receivedCents', '') is not null
        then greatest((v_payment ->> 'receivedCents')::bigint
                      - (v_payment ->> 'amountCents')::bigint, 0) end,
      'dueDate', case
        when v_payment ->> 'method' = 'fiado'
        then nullif(v_payment ->> 'dueDate', '') end);
  end loop;
  if v_paid <> v_total then
    if v_paid < v_total then
      raise exception 'A soma dos pagamentos ainda não fecha o total da venda.';
    else
      raise exception 'A soma dos pagamentos passa do total da venda. Ajuste os valores (o troco é calculado pelo valor recebido em dinheiro).';
    end if;
  end if;

  -- Cliente identificado precisa ser da empresa. A linha fica
  -- travada (for update) para duas vendas fiadas simultâneas do
  -- mesmo cliente não estourarem o limite juntas.
  if p_customer_id is not null then
    select * into v_customer from public.customers
    where id = p_customer_id and company_id = p_company_id
    for update;
    if not found then
      raise exception 'Cliente não encontrado nesta empresa. Selecione o cliente de novo ou cadastre no PDV.';
    end if;
  end if;

  -- Fiado (venda a prazo): exige cliente cadastrado e ativo e
  -- respeita o limite de crédito quando definido (contas a receber
  -- pendentes do cliente + fiado desta venda <= limite).
  if v_fiado_cents > 0 then
    if p_customer_id is null then
      raise exception 'Venda fiada exige cliente cadastrado: selecione o cliente ou cadastre no PDV. Nome digitado sem cadastro não basta para fiado.';
    end if;
    if not v_customer.active then
      raise exception 'O cliente % está inativo e não pode comprar fiado. Reative o cliente ou receba à vista.',
        v_customer.name;
    end if;
    v_fiado_due := coalesce(v_fiado_due, now() + interval '30 days');
    if v_fiado_due::date < current_date then
      raise exception 'O vencimento do fiado não pode ser no passado. Escolha uma data de hoje em diante.';
    end if;
    select coalesce(sum(amount_cents), 0) into v_open_receivable
    from public.financial_entries
    where company_id = p_company_id
      and customer_id = p_customer_id
      and type = 'receita'
      and status = 'pendente';
    if v_customer.credit_limit_cents is not null
       and v_open_receivable + v_fiado_cents
           > v_customer.credit_limit_cents then
      raise exception 'Limite de fiado de % estourado: limite de %, já usado % em contas a receber pendentes, disponível %; o fiado desta venda é %. Reduza o valor fiado ou receba parte à vista.',
        v_customer.name,
        public.format_brl(v_customer.credit_limit_cents),
        public.format_brl(v_open_receivable),
        public.format_brl(greatest(
          v_customer.credit_limit_cents - v_open_receivable, 0)),
        public.format_brl(v_fiado_cents);
    end if;
  end if;

  insert into public.sales (
    id, company_id, branch_id, cash_session_id, operator_id, operator_name,
    customer_id, customer_name, customer_document, items, product_ids,
    subtotal_cents, discount_cents, discount_percent,
    discount_applied_by_id, discount_applied_by_name,
    discount_authorized_by_id, discount_authorized_by_name,
    total_cents, cost_cents, status, payment_method, payments,
    stock_override_authorized_by_id, stock_override_authorized_by_name,
    fiscal_status)
  values (
    p_sale_id, p_company_id, p_branch_id, p_session_id, auth.uid(),
    public.current_user_name(),
    p_customer_id,
    nullif(trim(coalesce(p_customer_name, '')), ''),
    nullif(trim(coalesce(p_customer_document, '')), ''),
    v_items_snapshot, v_product_ids,
    v_subtotal, v_discount, v_discount_percent,
    case when v_discount > 0 then auth.uid() end,
    case when v_discount > 0 then public.current_user_name() end,
    case when v_discount > 0 then auth.uid() end,
    case when v_discount > 0 then public.current_user_name() end,
    v_total, v_cost_total, 'finalizada', v_primary_method, v_payments,
    case when array_length(v_without_stock, 1) is not null then auth.uid() end,
    case when array_length(v_without_stock, 1) is not null
         then public.current_user_name() end,
    'nao_emitido');

  -- Fiado vira conta a receber no Financeiro (uma só, pelo total
  -- fiado da venda), com cliente, venda e vencimento escolhidos.
  if v_fiado_cents > 0 then
    insert into public.financial_entries (
      company_id, type, category, description, amount_cents, due_date,
      status, branch_id, customer_id, sale_id)
    values (
      p_company_id, 'receita', 'Venda fiada',
      'Venda fiada para ' || v_customer.name,
      v_fiado_cents, v_fiado_due, 'pendente', p_branch_id,
      p_customer_id, p_sale_id);
  end if;

  -- Um movimento por forma de pagamento + agregados da sessão. O
  -- fiado entra no movimento e nos totais por forma, mas NÃO no
  -- dinheiro esperado da gaveta (só 'dinheiro' entra, abaixo).
  v_totals := v_session.payment_totals_cents;
  for v_payment in select * from jsonb_array_elements(v_payments)
  loop
    insert into public.cash_movements (
      company_id, session_id, branch_id, type, amount_cents,
      payment_method, sale_id, operator_id, operator_name)
    values (
      p_company_id, p_session_id, p_branch_id, 'venda',
      (v_payment ->> 'amountCents')::bigint, v_payment ->> 'method',
      p_sale_id, auth.uid(), public.current_user_name());
    v_totals := jsonb_set(
      v_totals, array[v_payment ->> 'method'],
      to_jsonb(coalesce((v_totals ->> (v_payment ->> 'method'))::bigint, 0)
               + (v_payment ->> 'amountCents')::bigint));
    if v_payment ->> 'method' = 'dinheiro' then
      v_cash_sales := v_cash_sales + (v_payment ->> 'amountCents')::bigint;
    end if;
  end loop;

  update public.cash_sessions set
    sales_total_cents = sales_total_cents + v_total,
    sales_count = sales_count + 1,
    cash_sales_cents = cash_sales_cents + v_cash_sales,
    expected_cash_cents = expected_cash_cents + v_cash_sales,
    payment_totals_cents = v_totals
  where id = p_session_id;

  insert into public.operation_history (
    company_id, action, branch_id, session_id, sale_id, amount_cents,
    description, user_id, user_name)
  values (
    p_company_id, 'venda', p_branch_id, p_session_id, p_sale_id, v_total,
    'Venda finalizada de ' || v_total || ' centavos ('
      || jsonb_array_length(v_items_snapshot) || ' item(ns)).'
      || case when v_fiado_cents > 0
              then ' Fiado de ' || v_fiado_cents
                   || ' centavos para ' || v_customer.name
                   || ', vencimento '
                   || to_char(v_fiado_due, 'DD/MM/YYYY')
                   || ' (conta a receber no Financeiro).'
              else '' end,
    auth.uid(), public.current_user_name());

  if v_discount > 0 then
    insert into public.operation_history (
      company_id, action, branch_id, session_id, sale_id, amount_cents,
      description, user_id, user_name)
    values (
      p_company_id, 'desconto_autorizado', p_branch_id, p_session_id,
      p_sale_id, v_discount,
      'Desconto de ' || v_discount || ' centavos (' || v_discount_percent
        || '%) aplicado/autorizado na venda.',
      auth.uid(), public.current_user_name());
  end if;

  return jsonb_build_object(
    'saleId', p_sale_id,
    'totalCents', v_total,
    'changeCents', v_change,
    'alreadyExisted', false);
end;
$$;

create or replace function public.cancel_sale(
  p_company_id uuid,
  p_sale_id uuid,
  p_branch_id uuid,
  p_session_id uuid,
  p_reason text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_role text := public.company_role(p_company_id);
  v_sale public.sales%rowtype;
  v_session public.cash_sessions%rowtype;
  v_item jsonb;
  v_missing text[] := '{}';
  v_payments jsonb;
  v_payment jsonb;
  v_totals jsonb;
  v_cash_refunds bigint := 0;
  v_linked_settled integer := 0;
  v_linked_pending integer := 0;
begin
  if v_role is null or v_role not in ('dono', 'administrador', 'gerente', 'caixa') then
    raise exception 'Seu papel não opera o PDV/caixa.';
  end if;
  if v_role not in ('dono', 'administrador', 'gerente') then
    raise exception 'Cancelar venda só com gerente, administrador ou dono.';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Informe o motivo do cancelamento.';
  end if;

  select * into v_sale from public.sales
  where id = p_sale_id and company_id = p_company_id
  for update;
  if not found then
    raise exception 'Venda não encontrada.';
  end if;
  if v_sale.status = 'cancelada' then
    return jsonb_build_object('alreadyCancelled', true);
  end if;
  if v_sale.status <> 'finalizada' then
    raise exception 'Só venda finalizada pode ser cancelada.';
  end if;
  if v_sale.branch_id is not null and v_sale.branch_id <> p_branch_id then
    raise exception 'Esta venda é de outra filial.';
  end if;

  select * into v_session from public.cash_sessions
  where id = p_session_id and company_id = p_company_id
  for update;
  if not found then
    raise exception 'Caixa não encontrado. Abra o caixa da filial para continuar.';
  end if;
  if v_session.status <> 'aberta' then
    raise exception 'Este caixa já foi fechado. Abra um novo caixa para continuar.';
  end if;
  if v_session.branch_id <> p_branch_id then
    raise exception 'O caixa aberto é de outra filial. Selecione a filial correta.';
  end if;

  -- Fiado vinculado: conta a receber já recebida bloqueia o
  -- cancelamento (desfaça a baixa no Financeiro antes); pendente é
  -- cancelada junto, com o motivo registrado.
  select count(*) filter (where status in ('pago', 'recebido')),
         count(*) filter (where status = 'pendente')
    into v_linked_settled, v_linked_pending
  from public.financial_entries
  where company_id = p_company_id and sale_id = p_sale_id;
  if v_linked_settled > 0 then
    raise exception 'Esta venda tem fiado já recebido no Financeiro e não pode ser cancelada. Desfaça a baixa da conta a receber no Financeiro antes de cancelar a venda.';
  end if;
  update public.financial_entries
  set status = 'cancelado',
      cancel_reason = 'Venda cancelada — ' || trim(p_reason)
  where company_id = p_company_id
    and sale_id = p_sale_id
    and status = 'pendente';

  -- Devolve o estoque (produto excluído depois da venda é ignorado e
  -- fica registrado na descrição da auditoria).
  for v_item in select * from jsonb_array_elements(v_sale.items)
  loop
    update public.products
    set stock_qty = round(stock_qty + (v_item ->> 'quantity')::numeric, 3)
    where id = (v_item ->> 'productId')::uuid and company_id = p_company_id;
    if not found then
      v_missing := v_missing || (v_item ->> 'name');
    end if;
  end loop;

  update public.sales set
    status = 'cancelada',
    cancelled_at = now(),
    cancelled_by_id = auth.uid(),
    cancelled_by_name = public.current_user_name(),
    cancel_reason = trim(p_reason)
  where id = p_sale_id;

  v_payments := case
    when jsonb_array_length(v_sale.payments) > 0 then v_sale.payments
    else jsonb_build_array(jsonb_build_object(
      'method', coalesce(v_sale.payment_method, 'outro'),
      'amountCents', v_sale.total_cents))
    end;

  v_totals := v_session.payment_totals_cents;
  for v_payment in select * from jsonb_array_elements(v_payments)
  loop
    insert into public.cash_movements (
      company_id, session_id, branch_id, type, amount_cents,
      payment_method, sale_id, operator_id, operator_name, reason)
    values (
      p_company_id, p_session_id, p_branch_id, 'estorno',
      (v_payment ->> 'amountCents')::bigint, v_payment ->> 'method',
      p_sale_id, auth.uid(), public.current_user_name(), trim(p_reason));
    v_totals := jsonb_set(
      v_totals, array[v_payment ->> 'method'],
      to_jsonb(coalesce((v_totals ->> (v_payment ->> 'method'))::bigint, 0)
               - (v_payment ->> 'amountCents')::bigint));
    if v_payment ->> 'method' = 'dinheiro' then
      v_cash_refunds := v_cash_refunds + (v_payment ->> 'amountCents')::bigint;
    end if;
  end loop;

  update public.cash_sessions set
    sales_total_cents = sales_total_cents - v_sale.total_cents,
    cancelled_sales_count = cancelled_sales_count + 1,
    cancelled_total_cents = cancelled_total_cents + v_sale.total_cents,
    cash_refunds_cents = cash_refunds_cents + v_cash_refunds,
    expected_cash_cents = expected_cash_cents - v_cash_refunds,
    payment_totals_cents = v_totals
  where id = p_session_id;

  insert into public.operation_history (
    company_id, action, branch_id, session_id, sale_id, amount_cents,
    description, user_id, user_name)
  values (
    p_company_id, 'cancelamento_venda', p_branch_id, p_session_id, p_sale_id,
    v_sale.total_cents,
    'Venda de ' || v_sale.total_cents || ' centavos cancelada — '
      || trim(p_reason)
      || case when array_length(v_missing, 1) is not null
              then ' Estoque não devolvido (produto excluído): '
                   || array_to_string(v_missing, ', ') || '.'
              else '' end
      || case when v_linked_pending > 0
              then ' Conta a receber do fiado cancelada junto.'
              else '' end,
    auth.uid(), public.current_user_name());

  insert into public.operation_history (
    company_id, action, branch_id, session_id, sale_id, amount_cents,
    description, user_id, user_name)
  values (
    p_company_id, 'estorno', p_branch_id, p_session_id, p_sale_id,
    v_sale.total_cents,
    'Estorno de ' || v_sale.total_cents || ' centavos registrado no caixa aberto.',
    auth.uid(), public.current_user_name());

  return jsonb_build_object('alreadyCancelled', false);
end;
$$;

-- RPCs só para usuário autenticado (nunca anon/public). As funções
-- recriadas mantêm os grants; reafirmar aqui é idempotente.
revoke execute on function public.update_company_settings(uuid, jsonb)
  from public, anon;
revoke execute on function public.finalize_sale(uuid, uuid, uuid, uuid, jsonb, bigint, jsonb, uuid, text, text, boolean) from public, anon;
revoke execute on function public.cancel_sale(uuid, uuid, uuid, uuid, text) from public, anon;
grant execute on function public.update_company_settings(uuid, jsonb)
  to authenticated;
grant execute on function public.finalize_sale(uuid, uuid, uuid, uuid, jsonb, bigint, jsonb, uuid, text, text, boolean) to authenticated;
grant execute on function public.cancel_sale(uuid, uuid, uuid, uuid, text) to authenticated;
revoke execute on function public.save_customer(uuid, uuid, jsonb)
  from public, anon;
revoke execute on function public.delete_customer(uuid, uuid)
  from public, anon;
revoke execute on function public.save_financial_entry(uuid, uuid, jsonb)
  from public, anon;
revoke execute on function public.settle_financial_entry(uuid, uuid, timestamptz, text)
  from public, anon;
revoke execute on function public.unsettle_financial_entry(uuid, uuid)
  from public, anon;
revoke execute on function public.cancel_financial_entry(uuid, uuid, text)
  from public, anon;
grant execute on function public.save_customer(uuid, uuid, jsonb)
  to authenticated;
grant execute on function public.delete_customer(uuid, uuid)
  to authenticated;
grant execute on function public.save_financial_entry(uuid, uuid, jsonb)
  to authenticated;
grant execute on function public.settle_financial_entry(uuid, uuid, timestamptz, text)
  to authenticated;
grant execute on function public.unsettle_financial_entry(uuid, uuid)
  to authenticated;
grant execute on function public.cancel_financial_entry(uuid, uuid, text)
  to authenticated;
