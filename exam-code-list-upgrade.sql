-- Apply after exam-question-solutions-upgrade.sql.
begin;

do $upgrade$
begin
  if not exists (
    select 1 from pg_proc
    where oid = to_regprocedure('public.jkj_portal(text,jsonb)')
      and strpos(prosrc, 'jkj_private.jkj_portal_without_code_history') > 0
  ) then
    raise exception 'Apply exam-question-solutions-upgrade.sql before the exam code list upgrade.';
  end if;
end
$upgrade$;

create or replace function public.jkj_portal(action text, payload jsonb default '{}'::jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $function$
declare
  result jsonb;
  code_version integer;
  current_code text;
  activity_logs jsonb;
  code_history jsonb;
begin
  -- The original RPC verifies the caller and applies its existing validation first.
  result := jkj_private.jkj_portal_without_code_history(action, payload);

  if action in ('admin.setExamCode', 'admin.setAccessSettings')
    and result ? 'examCodeVersion' and nullif(btrim(payload->>'examCode'), '') is not null
  then
    code_version := (result->>'examCodeVersion')::integer;
    insert into jkj_private.exam_code_history(version, secret_id)
    values (code_version, vault.create_secret(upper(btrim(payload->>'examCode'))));
  elsif action = 'admin.overview' and payload->'includeExamCodes' = 'true'::jsonb then
    select secret.decrypted_secret into current_code
    from jkj_private.exam_code_history history
    join vault.decrypted_secrets secret on secret.id = history.secret_id
    where history.version = (result #>> '{accessSettings,examCodeVersion}')::integer
      and (result #>> '{accessSettings,hasExamCode}')::boolean;

    select coalesce(jsonb_agg(
      case when secret.id is not null
        then logs.entry || jsonb_build_object('savedExamCode', secret.decrypted_secret)
        else logs.entry
      end order by logs.position), '[]'::jsonb)
    into activity_logs
    from jsonb_array_elements(result->'activityLogs') with ordinality as logs(entry, position)
    left join jkj_private.exam_code_history history
      on logs.entry->>'eventType' = 'code_updated'
      and history.version::text = logs.entry #>> '{details,version}'
    left join vault.decrypted_secrets secret on secret.id = history.secret_id;

    select coalesce(jsonb_agg(jsonb_build_object(
      'id', coalesce(log.id, history.secret_id),
      'createdAt', coalesce(log.created_at, secret.created_at),
      'details', coalesce(log.details, jsonb_build_object('version', history.version)),
      'savedExamCode', secret.decrypted_secret
    ) order by coalesce(log.created_at, secret.created_at) desc, coalesce(log.id, history.secret_id)), '[]'::jsonb)
    into code_history
    from jkj_private.exam_code_history history
    full join (
      select id, created_at, details
      from jkj_private.exam_activity_logs
      where event_type = 'code_updated'
    ) log on log.details->>'version' = history.version::text
    left join vault.decrypted_secrets secret on secret.id = history.secret_id
    where log.id is not null or secret.id is not null;

    result := jsonb_set(result, '{examCodeHistory}', code_history);
    result := jsonb_set(result, '{activityLogs}', activity_logs);
    result := jsonb_set(result, '{accessSettings,savedExamCode}',
      coalesce(to_jsonb(current_code), 'null'::jsonb));
  end if;

  return result;
end
$function$;

notify pgrst, 'reload schema';
commit;
