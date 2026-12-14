begin;

-- Run after exam-back-lock-upgrade.sql. Section B is disabled until configured.
create table if not exists jkj_private.written_settings (
  id boolean primary key default true check (id),
  enabled boolean not null default false,
  duration_minutes integer not null default 30 check (duration_minutes between 1 and 180),
  questions jsonb not null default '["","","","",""]'
);
insert into jkj_private.written_settings (id) values (true) on conflict do nothing;

alter table jkj_private.attempts
  add column if not exists written_questions jsonb,
  add column if not exists written_duration_minutes integer,
  add column if not exists written_started_at timestamptz,
  add column if not exists written_uploads jsonb not null default '{}';

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('jkj-written-answers', 'jkj-written-answers', false, 800000, array['image/jpeg'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

create or replace function public.jkj_admin_written(action text, payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = ''
as $function$
declare
  viewer uuid := auth.uid();
  config jkj_private.written_settings%rowtype;
  attempt jkj_private.attempts%rowtype;
  prompts jsonb;
begin
  if viewer is null then
    raise sqlstate 'PT401' using message = 'Sign in to continue.';
  end if;
  if not exists (
    select 1 from auth.users u join jkj_private.admins a on a.email = lower(u.email)
    where u.id = viewer and u.email_confirmed_at is not null
      and (a.user_id = viewer or a.user_id is null)
  ) then
    raise sqlstate 'PT403' using message = 'Administrator access is required.';
  end if;

  case action
    when 'admin.writtenSettings' then
      select * into config from jkj_private.written_settings where id;
    when 'admin.saveWrittenSettings' then
      if coalesce(jsonb_typeof(payload->'enabled'), '') <> 'boolean'
        or coalesce(payload->>'durationMinutes', '') !~ '^[0-9]{1,3}$'
        or coalesce(jsonb_typeof(payload->'questions'), '') <> 'array' then
        raise sqlstate 'PT400' using message = 'Enter five questions and a duration from 1 to 180 minutes.';
      end if;
      if (payload->>'durationMinutes')::integer not between 1 and 180
        or jsonb_array_length(payload->'questions') <> 5
        or exists (
          select 1 from jsonb_array_elements(payload->'questions') as q(item)
          where jsonb_typeof(item) <> 'string' or length(item #>> '{}') > 1000
        ) then
        raise sqlstate 'PT400' using message = 'Enter five questions and a duration from 1 to 180 minutes.';
      end if;
      select jsonb_agg(regexp_replace(item, '^[[:space:]]+|[[:space:]]+$', '', 'g') order by num)
      into prompts from jsonb_array_elements_text(payload->'questions') with ordinality as q(item, num);
      if (payload->>'enabled')::boolean then
        if prompts @> '[""]'::jsonb then
          raise sqlstate 'PT400' using message = 'Fill in all five written questions before enabling Section B.';
        end if;
        if (select count(*) from jkj_private.questions where active) < 50 then
          raise sqlstate 'PT409' using message = 'Section A requires at least 50 active MCQs.';
        end if;
      end if;
      update jkj_private.written_settings
      set enabled = (payload->>'enabled')::boolean,
          duration_minutes = (payload->>'durationMinutes')::integer, questions = prompts
      where id returning * into config;
    when 'admin.writtenReview' then
      if coalesce(payload->>'id', '') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
        raise sqlstate 'PT400' using message = 'Choose a valid attempt.';
      end if;
      select * into attempt from jkj_private.attempts where id = (payload->>'id')::uuid;
      if not found then
        raise sqlstate 'PT404' using message = 'Attempt not found.';
      end if;
      if attempt.submitted_at is null and attempt.deadline > clock_timestamp() and attempt.back_locked_at is null then
        raise sqlstate 'PT409' using message = 'This examination is still in progress.';
      end if;
      return jsonb_build_object('answers', coalesce((
        select jsonb_agg(jsonb_build_object(
          'question', q.prompt, 'path', attempt.written_uploads->>(q.num - 1)::text
        ) order by q.num)
        from jsonb_array_elements_text(attempt.written_questions) with ordinality as q(prompt, num)
      ), '[]'::jsonb));
    else raise sqlstate 'PT400' using message = 'Unknown action.';
  end case;
  return jsonb_build_object('enabled', config.enabled, 'durationMinutes', config.duration_minutes, 'questions', config.questions);
end;
$function$;

revoke all on function public.jkj_admin_written(text, jsonb) from public, anon;
grant execute on function public.jkj_admin_written(text, jsonb) to authenticated;

create or replace function public.jkj_employee_portal(
  action text, payload jsonb default '{}'::jsonb, session_token text default null
) returns jsonb
language plpgsql
security definer set search_path = ''
as $function$
declare
  employee jkj_private.employees%rowtype;
  attempt jkj_private.attempts%rowtype;
  settings jkj_private.settings%rowtype;
  answer_question jsonb;
  option_index integer;
  minutes integer;
  total_active_questions integer;
  exam_questions jsonb;
  current_time_at_server timestamptz := clock_timestamp();
  token text;
  lookup_hash bytea;
  norm_emp_code text;
  norm_exam_code text;
  effective_expiry timestamptz;
  rate_key_emp text;
  existing_limit jkj_private.login_rate_limits%rowtype;
  failed_attempts integer;
  next_locked_until timestamptz;
  next_flags jsonb;
  target_q_id text;
  prev_attempt_number integer;
  event_name text;
  written_config jkj_private.written_settings%rowtype;
  written_index integer;
  photo_path text;
begin
  select * into settings from jkj_private.settings where id;

  if action = 'exam.login' then
    norm_emp_code := upper(btrim(coalesce(payload->>'employeeCode', payload->>'code', '')));
    norm_exam_code := upper(btrim(coalesce(payload->>'examCode', '')));

    if norm_emp_code !~ '^[A-Z0-9-]{1,32}$' or norm_exam_code !~ '^[A-Z0-9-]{4,32}$' then
      raise sqlstate 'PT400' using message = 'Enter a valid Employee ID and Common Exam Code.';
    end if;

    rate_key_emp := 'emp:' || norm_emp_code;
    select * into existing_limit from jkj_private.login_rate_limits where rate_key = rate_key_emp for update;
    if found and existing_limit.locked_until is not null and existing_limit.locked_until > current_time_at_server then
      perform jkj_private.log_exam_event('login_locked', null, null, jsonb_build_object('employeeCode', norm_emp_code));
      return jsonb_build_object(
        'ok', false,
        'status', 429,
        'error', 'Too many failed login attempts. Access is temporarily locked for 15 minutes. Please try again later or contact HR.'
      );
    end if;

    if not settings.access_enabled then
      perform jkj_private.log_exam_event('login_denied', null, null, jsonb_build_object('employeeCode', norm_emp_code, 'reason', 'access_disabled'));
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'Examination access is currently disabled. Please contact HR.'
      );
    end if;

    if settings.exam_code_hash is null or settings.exam_code_salt is null then
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'Examination access code has not been configured yet. Please contact HR.'
      );
    end if;

    effective_expiry := least(
      coalesce(settings.code_expires_at, settings.exam_closes_at),
      coalesce(settings.exam_closes_at, settings.code_expires_at)
    );
    if effective_expiry is not null and current_time_at_server >= effective_expiry then
      perform jkj_private.log_exam_event('login_failed', null, null, jsonb_build_object('employeeCode', norm_emp_code, 'reason', 'code_expired'));
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'This examination code has expired. Please contact HR.'
      );
    end if;

    if sha256(convert_to(settings.exam_code_salt || ':' || norm_exam_code, 'UTF8')) <> settings.exam_code_hash then
      insert into jkj_private.login_rate_limits as limits (rate_key, window_start, attempts, locked_until)
      values (rate_key_emp, current_time_at_server, 1, null)
      on conflict (rate_key) do update
      set window_start = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                              then current_time_at_server else limits.window_start end,
          attempts = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                          then 1 else limits.attempts + 1 end,
          locked_until = case
            when (case when limits.window_start <= current_time_at_server - interval '15 minutes' then 1 else limits.attempts + 1 end) >= 5
              then current_time_at_server + interval '15 minutes'
            else null end
      returning attempts, locked_until into failed_attempts, next_locked_until;

      perform jkj_private.log_exam_event('login_failed', null, null, jsonb_build_object('employeeCode', norm_emp_code, 'reason', 'invalid_exam_code', 'attempts', failed_attempts));
      if next_locked_until is not null then
        return jsonb_build_object(
          'ok', false,
          'status', 429,
          'error', 'Too many failed login attempts. Access is temporarily locked for 15 minutes. Please try again later or contact HR.'
        );
      end if;
      return jsonb_build_object(
        'ok', false,
        'status', 401,
        'error', 'Invalid Employee ID or Common Exam Code. Check your details and try again.'
      );
    end if;

    select * into employee from jkj_private.employees where upper(employee_code) = norm_emp_code for update;
    if not found then
      insert into jkj_private.login_rate_limits as limits (rate_key, window_start, attempts, locked_until)
      values (rate_key_emp, current_time_at_server, 1, null)
      on conflict (rate_key) do update
      set window_start = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                              then current_time_at_server else limits.window_start end,
          attempts = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                          then 1 else limits.attempts + 1 end,
          locked_until = case
            when (case when limits.window_start <= current_time_at_server - interval '15 minutes' then 1 else limits.attempts + 1 end) >= 5
              then current_time_at_server + interval '15 minutes'
            else null end
      returning attempts, locked_until into failed_attempts, next_locked_until;

      perform jkj_private.log_exam_event('login_failed', null, null, jsonb_build_object('employeeCode', norm_emp_code, 'reason', 'employee_not_found', 'attempts', failed_attempts));
      if next_locked_until is not null then
        return jsonb_build_object(
          'ok', false,
          'status', 429,
          'error', 'Too many failed login attempts. Access is temporarily locked for 15 minutes. Please try again later or contact HR.'
        );
      end if;
      return jsonb_build_object(
        'ok', false,
        'status', 401,
        'error', 'Invalid Employee ID or Common Exam Code. Check your details and try again.'
      );
    end if;

    -- Valid code and valid employee ID: clear rate limit counter
    delete from jkj_private.login_rate_limits where rate_key = rate_key_emp;

    if not employee.active then
      perform jkj_private.log_exam_event('login_denied', employee.id, null, jsonb_build_object('reason', 'inactive'));
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'Your employee account is inactive. Please contact HR.'
      );
    end if;

    if not employee.eligible or not employee.exam_assigned then
      perform jkj_private.log_exam_event('login_denied', employee.id, null, jsonb_build_object('reason', 'not_assigned_or_ineligible'));
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'You are not assigned or eligible for this examination. Please contact HR.'
      );
    end if;

    select * into attempt from jkj_private.attempts where employee_id = employee.id and is_current for update;
    if found then
      if attempt.back_locked_at is not null then
        return jsonb_build_object('ok', false, 'status', 423, 'error', 'This examination was not submitted because you pressed Back. Contact HR to allow re-entry.');
      end if;
      if attempt.submitted_at is not null then
        perform jkj_private.log_exam_event('login_denied', employee.id, attempt.id, jsonb_build_object('reason', 'already_submitted'));
        return jsonb_build_object(
          'ok', false,
          'status', 409,
          'error', 'You have already completed this examination. Please contact HR if you require further assistance.'
        );
      end if;
      if current_time_at_server >= attempt.deadline and
        (attempt.written_questions is null or attempt.written_started_at is not null) then
        update jkj_private.attempts
        set finalized_at = coalesce(finalized_at, current_time_at_server)
        where id = attempt.id;
        perform jkj_private.log_exam_event('exam_expired_finalized', employee.id, attempt.id, '{}'::jsonb);
        return jsonb_build_object(
          'ok', false,
          'status', 409,
          'error', 'Your examination time has expired and your saved answers have been finalized. Please contact HR if you require further assistance.'
        );
      end if;
    end if;

    -- Single active examination session per employee
    delete from jkj_private.employee_sessions
    where employee_id = employee.id or expires_at <= current_time_at_server;

    token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
    insert into jkj_private.employee_sessions (token_hash, employee_id, expires_at)
    values (sha256(convert_to(token, 'UTF8')), employee.id, current_time_at_server + interval '12 hours');

    perform jkj_private.log_exam_event(
      case when attempt.id is not null then 'login_resume' else 'login_success' end,
      employee.id,
      attempt.id,
      jsonb_build_object('codeVersion', settings.exam_code_version)
    );

    return jsonb_build_object(
      'token', token,
      'hasInProgressAttempt', (attempt.id is not null),
      'employee', jsonb_build_object(
        'id', employee.id,
        'name', employee.name,
        'code', employee.employee_code,
        'branch', employee.branch,
        'department', employee.department,
        'designation', employee.designation
      )
    );
  end if;

  if coalesce(session_token, '') !~ '^[a-f0-9]{64}$' then
    raise sqlstate 'PT401' using message = 'Sign in to continue.';
  end if;
  lookup_hash := sha256(convert_to(session_token, 'UTF8'));

  if action = 'exam.logout' then
    delete from jkj_private.employee_sessions as sessions where sessions.token_hash = lookup_hash;
    return '{}'::jsonb;
  end if;

  select e.* into employee from jkj_private.employee_sessions as sessions
    join jkj_private.employees e on e.id = sessions.employee_id
    where sessions.token_hash = lookup_hash and sessions.expires_at > current_time_at_server
    for update of e;
  if not found then
    raise sqlstate 'PT401' using message = 'Your session has expired. Sign in again.';
  end if;

  if not employee.active or not employee.eligible or not employee.exam_assigned then
    delete from jkj_private.employee_sessions where employee_id = employee.id;
    raise sqlstate 'PT403' using message = 'Your examination access is no longer active. Please contact HR.';
  end if;

  select * into attempt from jkj_private.attempts where employee_id = employee.id and is_current for update;
  current_time_at_server := clock_timestamp();
  if action = 'exam.leave' then
    if attempt.id is null or attempt.submitted_at is not null then
      return jsonb_build_object('locked', false);
    end if;
    if attempt.back_locked_at is not null then
      return jsonb_build_object('locked', true);
    end if;
    if current_time_at_server >= attempt.deadline then
      return jsonb_build_object('locked', false);
    end if;
    update jkj_private.attempts set back_locked_at = current_time_at_server where id = attempt.id;
    perform jkj_private.log_exam_event('exam_back_locked', employee.id, attempt.id,
      jsonb_build_object('reason', 'browser_back', 'answeredCount', (select count(*) from jsonb_object_keys(attempt.answers))));
    return jsonb_build_object('locked', true);
  end if;
  if attempt.back_locked_at is not null then
    raise sqlstate 'PT423' using message = 'This examination was not submitted because you pressed Back. Contact HR to allow re-entry.';
  end if;
  select * into written_config from jkj_private.written_settings where id;
  minutes := case
    when attempt.written_questions is not null or (attempt.id is null and written_config.enabled)
      then 30 else settings.duration_minutes end;
  select count(*) into total_active_questions from jkj_private.questions where active;

  if attempt.written_questions is not null and attempt.written_started_at is null
    and attempt.submitted_at is null and (
      action = 'exam.submit' or
      (action in ('exam.status', 'exam.start') and current_time_at_server >= attempt.deadline)
    ) then
    update jkj_private.attempts
    set written_started_at = current_time_at_server,
        deadline = current_time_at_server + make_interval(mins => attempt.written_duration_minutes),
        finalized_at = null
    where id = attempt.id returning * into attempt;
    perform jkj_private.log_exam_event('exam_written_started', employee.id, attempt.id, '{}'::jsonb);
    -- Retrying Section A submission only returns the current Section B state.
    action := 'exam.status';
  end if;

  if attempt.id is not null and attempt.submitted_at is null and current_time_at_server >= attempt.deadline
    and attempt.finalized_at is null
    and (attempt.written_questions is null or attempt.written_started_at is not null) then
    update jkj_private.attempts set finalized_at = current_time_at_server where id = attempt.id returning * into attempt;
    perform jkj_private.log_exam_event('exam_expired_finalized', employee.id, attempt.id, '{}'::jsonb);
  end if;

  case action
    when 'exam.status' then
      null;

    when 'exam.start' then
      if attempt.id is null then
        if not coalesce((payload->>'confirmed')::boolean, false) then
          raise sqlstate 'PT400' using message = 'Confirm your employee details and examination instructions before starting.';
        end if;
        if not settings.access_enabled then
          raise sqlstate 'PT403' using message = 'Examination access is currently disabled. Please contact HR.';
        end if;
        effective_expiry := least(
          coalesce(settings.code_expires_at, settings.exam_closes_at),
          coalesce(settings.exam_closes_at, settings.code_expires_at)
        );
        if effective_expiry is not null and current_time_at_server >= effective_expiry then
          raise sqlstate 'PT403' using message = 'This examination has closed. Please contact HR.';
        end if;

        if written_config.enabled and total_active_questions < 50 then
          raise sqlstate 'PT409' using message = 'Section A requires at least 50 active MCQs. Contact HR.';
        end if;
        select jsonb_agg(
          jsonb_build_object(
            'id', q.id,
            'english', q.english,
            'hindi', q.hindi,
            'options', (
              select jsonb_agg(
                jsonb_build_object(
                  'english', opt.item->>'english',
                  'hindi', opt.item->>'hindi',
                  'sourceIndex', opt.ord - 1
                )
                order by random()
              )
              from jsonb_array_elements(q.options) with ordinality as opt(item, ord)
            )
          )
          order by random()
        )
        into exam_questions
        from (
          select id, english, hindi, options from jkj_private.questions
          where active order by random()
          limit (case when written_config.enabled then 50 else null end)
        ) q;

        if exam_questions is null then
          raise sqlstate 'PT409' using message = 'No questions are available.';
        end if;

        select coalesce(max(attempt_number), 0) into prev_attempt_number
        from jkj_private.attempts where employee_id = employee.id;

        current_time_at_server := clock_timestamp();
        insert into jkj_private.attempts (
          employee_id, questions, started_at, deadline, attempt_number, is_current, exam_code_version,
          written_questions, written_duration_minutes
        )
        values (
          employee.id,
          exam_questions,
          current_time_at_server,
          current_time_at_server + make_interval(mins => minutes),
          prev_attempt_number + 1,
          true,
          settings.exam_code_version,
          case when written_config.enabled then written_config.questions end,
          case when written_config.enabled then written_config.duration_minutes end
        )
        returning * into attempt;

        perform jkj_private.log_exam_event('exam_started', employee.id, attempt.id, jsonb_build_object('attemptNumber', attempt.attempt_number));
      elsif attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        perform jkj_private.log_exam_event('exam_resumed', employee.id, attempt.id, jsonb_build_object('attemptNumber', attempt.attempt_number));
      end if;

    when 'exam.answer', 'exam.submit', 'exam.flag' then
      if attempt.id is null then
        raise sqlstate 'PT409' using message = 'Start the exam first.';
      end if;
      if attempt.written_started_at is null
        and attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        if action = 'exam.submit' then
          update jkj_private.attempts
          set submitted_at = current_time_at_server,
              finalized_at = current_time_at_server
          where id = attempt.id returning * into attempt;
          perform jkj_private.log_exam_event('exam_submitted', employee.id, attempt.id, jsonb_build_object('answeredCount', (select count(*) from jsonb_object_keys(attempt.answers))));
        elsif action = 'exam.flag' then
          target_q_id := payload->>'questionId';
          select item into answer_question from jsonb_array_elements(attempt.questions) as item
            where item->>'id' = target_q_id;
          if answer_question is null then
            raise sqlstate 'PT400' using message = 'Choose a valid question.';
          end if;
          if coalesce(attempt.review_flags, '[]'::jsonb) @> to_jsonb(target_q_id) then
            select coalesce(jsonb_agg(elem), '[]'::jsonb) into next_flags
            from jsonb_array_elements_text(coalesce(attempt.review_flags, '[]'::jsonb)) as elem
            where elem <> target_q_id;
          else
            next_flags := coalesce(attempt.review_flags, '[]'::jsonb) || to_jsonb(target_q_id);
          end if;
          update jkj_private.attempts set review_flags = next_flags
            where id = attempt.id returning * into attempt;
        else
          select item into answer_question from jsonb_array_elements(attempt.questions) as item
            where item->>'id' = payload->>'questionId';
          if answer_question is null or coalesce(payload->>'option', '') !~ '^[0-3]$' then
            raise sqlstate 'PT400' using message = 'Choose a valid question and option.';
          end if;
          option_index := (payload->>'option')::integer;
          if answer_question->'options'->option_index is null then
            raise sqlstate 'PT400' using message = 'Choose a valid option.';
          end if;
          update jkj_private.attempts set answers = jsonb_set(
            answers, array[payload->>'questionId'], to_jsonb(option_index)
          ) where id = attempt.id returning * into attempt;
        end if;
      end if;

    when 'exam.writtenUploadSlot', 'exam.writtenSave' then
      if coalesce(payload->>'questionIndex', '') !~ '^[0-4]$' then
        raise sqlstate 'PT400' using message = 'Choose a valid written question.';
      end if;
      written_index := (payload->>'questionIndex')::integer;
      if attempt.written_started_at is null or attempt.submitted_at is not null
        or current_time_at_server >= attempt.deadline then
        raise sqlstate 'PT409' using message = 'Section B is closed or has not started.';
      end if;
      photo_path := attempt.id::text || '/' || written_index || '.jpg';
      if action = 'exam.writtenUploadSlot' then
        return jsonb_build_object('path', photo_path, 'saved', attempt.written_uploads ? written_index::text);
      end if;
      if not exists (
        select 1 from storage.objects where bucket_id = 'jkj-written-answers' and name = photo_path
      ) then
        raise sqlstate 'PT409' using message = 'The answer photo was not received. Try uploading again.';
      end if;
      update jkj_private.attempts
      set written_uploads = jsonb_set(written_uploads, array[written_index::text], to_jsonb(photo_path))
      where id = attempt.id returning * into attempt;

    when 'exam.writtenSubmit' then
      if attempt.written_started_at is null then
        raise sqlstate 'PT409' using message = 'Complete Section A first.';
      end if;
      if attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        if not (attempt.written_uploads ?& array['0', '1', '2', '3', '4']) then
          raise sqlstate 'PT409' using message = 'Upload all five answer photos before submitting.';
        end if;
        update jkj_private.attempts
        set submitted_at = current_time_at_server, finalized_at = current_time_at_server
        where id = attempt.id returning * into attempt;
        perform jkj_private.log_exam_event('exam_submitted', employee.id, attempt.id,
          jsonb_build_object('answeredCount', (select count(*) from jsonb_object_keys(attempt.answers)), 'writtenCount', 5));
      end if;

    when 'exam.logEvent' then
      event_name := btrim(coalesce(payload->>'eventType', ''));
      if event_name not in ('tab_hidden', 'window_blur', 'fullscreen_exit') then
        raise sqlstate 'PT400' using message = 'Invalid activity event.';
      end if;
      if attempt.id is not null and attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        perform jkj_private.log_exam_event('monitor_' || event_name, employee.id, attempt.id, coalesce(payload->'details', '{}'::jsonb));
      end if;

    else raise sqlstate 'PT400' using message = 'Unknown action.';
  end case;

  return jsonb_build_object(
    'name', employee.name,
    'backLockEnabled', true,
    'employee', jsonb_build_object(
      'id', employee.id,
      'name', employee.name,
      'code', employee.employee_code,
      'branch', employee.branch,
      'department', employee.department,
      'designation', employee.designation
    ),
    'examName', settings.exam_name,
    'totalQuestions', case when attempt.id is not null then jsonb_array_length(attempt.questions)
      when written_config.enabled then 50 else total_active_questions end,
    'writtenDurationMinutes', case when attempt.id is not null then attempt.written_duration_minutes
      when written_config.enabled then written_config.duration_minutes end,
    'totalMarks', settings.total_marks,
    'durationMinutes', minutes,
    'serverTime', current_time_at_server,
    'attempt', case when attempt.id is null then null else jsonb_build_object(
      'questions', attempt.questions,
      'answers', attempt.answers,
      'reviewFlags', coalesce(attempt.review_flags, '[]'::jsonb),
      'startedAt', attempt.started_at,
      'deadline', attempt.deadline,
      'written', case when attempt.written_questions is not null then jsonb_build_object(
        'started', attempt.written_started_at is not null,
        'questions', case when attempt.written_started_at is not null then attempt.written_questions else '[]'::jsonb end,
        'savedQuestions', (select coalesce(jsonb_agg(key::integer order by key), '[]'::jsonb)
          from jsonb_object_keys(attempt.written_uploads) as uploaded(key))
      ) end,
      'status', case when attempt.submitted_at is not null then 'submitted'
        when current_time_at_server >= attempt.deadline
          and (attempt.written_questions is null or attempt.written_started_at is not null)
          then 'expired' else 'in_progress' end
    ) end
  );
end;
$function$;


notify pgrst, 'reload schema';
commit;
