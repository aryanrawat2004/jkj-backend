begin;

create table if not exists jkj_private.written_evaluations (
  attempt_id uuid primary key references jkj_private.attempts(id),
  revision bigint not null default 0,
  status text not null default 'needs_review'
    check (status in ('needs_review','draft','queued','processing','failed','approved')),
  questions jsonb not null default '[]',
  remarks text not null default '',
  evidence jsonb,
  evidence_key text,
  job_token uuid,
  lease_until timestamptz,
  error text,
  approved_at timestamptz,
  updated_at timestamptz not null default now()
);

create table if not exists jkj_private.written_evaluation_events (
  id bigint generated always as identity primary key,
  attempt_id uuid not null references jkj_private.written_evaluations(attempt_id),
  actor uuid,
  event text not null,
  snapshot jsonb not null default '{}',
  created_at timestamptz not null default now()
);
alter table jkj_private.written_evaluations enable row level security;
alter table jkj_private.written_evaluation_events enable row level security;
create index if not exists written_evaluation_queue_idx
  on jkj_private.written_evaluations(status, updated_at) where status in ('queued','processing');
create index if not exists written_evaluation_audit_idx
  on jkj_private.written_evaluation_events(attempt_id,id);

create or replace function public.jkj_admin_evaluation(action text, payload jsonb)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  grade jkj_private.written_evaluations;
  attempt uuid;
  pages jsonb;
  fingerprint text;
  question jsonb;
  new_questions jsonb;
  new_marks jsonb;
  actor_id uuid := auth.uid();
begin
  if action = 'list' then
    perform public.jkj_admin_written('admin.writtenSettings','{}');
    return (select coalesce(jsonb_agg(to_jsonb(g) - 'evidence' - 'evidence_key' - 'job_token' - 'lease_until'), '[]')
      from jkj_private.written_evaluations g);
  end if;
  pages := public.jkj_admin_written('admin.writtenReview', jsonb_build_object('id',payload->>'id'))->'answers';
  attempt := (payload->>'id')::uuid;
  if action in ('detail','evidence') then
    select * into grade from jkj_private.written_evaluations where attempt_id = attempt;
    if action = 'evidence' then
      return jsonb_build_object('stored', pages, 'imported', case when grade.evidence->>'source' = 'imported' then grade.evidence->'photos' else '[]'::jsonb end);
    end if;
    return jsonb_build_object('evaluation', to_jsonb(grade) - 'evidence' - 'evidence_key' - 'job_token' - 'lease_until',
      'audit', (select coalesce(jsonb_agg(to_jsonb(events)), '[]') from (
        select actor, event, created_at from jkj_private.written_evaluation_events
        where attempt_id = attempt order by id desc limit 100
      ) events));
  end if;
  if action not in ('queue','import','draft','approve') then raise sqlstate 'PT400' using message = 'Invalid evaluation action.'; end if;
  insert into jkj_private.written_evaluations(attempt_id) values (attempt) on conflict do nothing;
  select * into grade from jkj_private.written_evaluations where attempt_id = attempt for update;
  if grade.status = 'approved' and (action <> 'queue' or payload->'reopen' is distinct from 'true'::jsonb) then
    raise sqlstate 'PT409' using message = 'This evaluation is approved.';
  end if;
  if grade.status = 'approved' and payload->'revision' is distinct from to_jsonb(grade.revision) then
    raise sqlstate 'PT409' using message = 'This evaluation changed. Reload it before re-evaluating.';
  end if;

  if action in ('queue','import') then
    if coalesce(payload->>'source','') = 'imported' or action = 'import' then
      if jsonb_typeof(payload->'photos') is distinct from 'array' then raise sqlstate 'PT400' using message = 'Choose answer sheet pages.'; end if;
      if jsonb_array_length(payload->'photos') not between 1 and 12 or exists (
        select 1 from jsonb_array_elements_text(payload->'photos') p
        where p is null or length(p)>1070000 or p !~ '^/9j/[A-Za-z0-9+/]*={0,2}$'
      ) then raise sqlstate 'PT400' using message = 'Choose up to 12 valid JPEG pages.'; end if;
      pages := jsonb_build_object('source','imported','photos',payload->'photos');
    elsif payload->>'source' = 'current' and grade.evidence is not null then
      pages := grade.evidence;
    else
      if jsonb_array_length(pages)=0 or exists(select 1 from jsonb_array_elements(pages) p where p->>'path' is null) then
        raise sqlstate 'PT400' using message = 'One or more original pages are missing and need review.';
      end if;
      pages := jsonb_build_object('source','stored','pages',pages);
    end if;
    fingerprint := encode(sha256(convert_to(pages::text,'UTF8')),'hex');
    if grade.status in ('queued','processing') or
      (grade.evidence_key = fingerprint and (action = 'import' or
        (grade.questions <> '[]'::jsonb and grade.status <> 'failed' and payload->>'retry' is distinct from 'true'))) then
      return to_jsonb(grade) - 'evidence' - 'evidence_key' - 'job_token' - 'lease_until';
    end if;
    if grade.evidence_key is distinct from fingerprint and grade.questions <> '[]'::jsonb then
      raise sqlstate 'PT409' using message = 'This attempt already has marks tied to a different answer sheet.';
    end if;
    if action = 'import' and grade.evidence is not null and grade.evidence_key is distinct from fingerprint then
      raise sqlstate 'PT409' using message = 'An answer sheet is already attached to this attempt.';
    end if;
    update jkj_private.written_evaluations set evidence=pages, evidence_key=fingerprint,
      status=case when action='queue' then 'queued' else 'needs_review' end,
      error=null, approved_at=null, revision=revision+1, updated_at=now()
      where attempt_id=attempt returning * into grade;
  else
    if grade.status in ('queued','processing') then raise sqlstate 'PT409' using message = 'Wait for AI processing to finish.'; end if;
    if payload->'revision' is distinct from to_jsonb(grade.revision) then
      raise sqlstate 'PT409' using message = 'This evaluation changed. Reload it before saving.';
    end if;
    if jsonb_typeof(payload->'questions') is distinct from 'array' then raise sqlstate 'PT400' using message = 'Enter five question reviews.'; end if;
    if jsonb_array_length(payload->'questions')<>5 or length(coalesce(payload->>'remarks',''))>4000 then
      raise sqlstate 'PT400' using message = 'Enter five question reviews and no more than 4000 remark characters.';
    end if;
    new_questions := '[]';
    new_marks := '[]';
    for question in select value from jsonb_array_elements(payload->'questions') loop
      if jsonb_typeof(question) <> 'object' or
        (coalesce(question->'mark','null'::jsonb) <> 'null'::jsonb and
          (jsonb_typeof(question->'mark') <> 'number' or question->>'mark' !~ '^([0-9]|10)$')) or
        length(coalesce(question->>'transcription',''))>5000 or length(coalesce(question->>'remark',''))>2000 then
        raise sqlstate 'PT400' using message = 'Each mark must be between 0 and 10.';
      end if;
      new_questions := new_questions || jsonb_build_array(
        coalesce(grade.questions->jsonb_array_length(new_questions),'{}') ||
        jsonb_build_object('mark',question->'mark','transcription',coalesce(question->>'transcription',''),
          'remark',coalesce(question->>'remark',''),'reviewStatus',case
          when action='approve' then 'approved' when question->>'mark' is null then 'needs_review' else 'reviewed' end));
      new_marks := new_marks || jsonb_build_array(question->'mark');
    end loop;
    if action='approve' and (payload->'verified' is distinct from 'true'::jsonb or new_marks @> '[null]'::jsonb
      or (grade.evidence is null and not exists(select 1 from jsonb_array_elements(pages) p where p->>'path' is not null))) then
      raise sqlstate 'PT400' using message = 'Verify the original sheet and enter all five marks before approving.';
    end if;
    update jkj_private.written_evaluations set questions=new_questions, remarks=coalesce(payload->>'remarks',''),
      status=case when action='approve' then 'approved' else 'draft' end,
      approved_at=case when action='approve' then now() else null end, error=null,
      revision=revision+1, updated_at=now() where attempt_id=attempt returning * into grade;
  end if;
  insert into jkj_private.written_evaluation_events(attempt_id,actor,event,snapshot)
    values(attempt,actor_id,action,jsonb_build_object('revision',grade.revision,'status',grade.status,'questions',grade.questions,'remarks',grade.remarks));
  return to_jsonb(grade) - 'evidence' - 'evidence_key' - 'job_token' - 'lease_until';
end;
$$;

create or replace function public.jkj_worker_evaluation(action text, payload jsonb)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  grade jkj_private.written_evaluations;
begin
  if action='claim' then
    select * into grade from jkj_private.written_evaluations
      where status='queued' or (status='processing' and lease_until < now())
      order by updated_at for update skip locked limit 1;
    if not found then return '{}'::jsonb; end if;
    update jkj_private.written_evaluations set status='processing', job_token=gen_random_uuid(),
      lease_until=now()+interval '3 minutes', updated_at=now() where attempt_id=grade.attempt_id returning * into grade;
    return to_jsonb(grade) || jsonb_build_object('prompts', (select written_questions from jkj_private.attempts where id=grade.attempt_id));
  end if;
  if action not in ('finish','fail') then raise sqlstate 'PT400' using message = 'Invalid worker action.'; end if;
  update jkj_private.written_evaluations
    set status=case when action='finish' then 'needs_review' else 'failed' end,
        questions=case when action='finish' then (select jsonb_agg(
          if_ai.value || case when questions->(if_ai.n::int-1)->>'reviewStatus' = 'reviewed' then
            jsonb_build_object('mark',questions->(if_ai.n::int-1)->'mark',
              'transcription',questions->(if_ai.n::int-1)->'transcription',
              'remark',questions->(if_ai.n::int-1)->'remark','reviewStatus','reviewed')
            else '{}'::jsonb end order by if_ai.n)
          from jsonb_array_elements(payload->'questions') with ordinality if_ai(value,n)) else questions end,
        error=case when action='fail' then left(payload->>'error', 500) else null end,
        revision=revision+1, job_token=null, lease_until=null, updated_at=now()
    where attempt_id=(payload->>'id')::uuid and job_token=(payload->>'token')::uuid and status='processing'
    returning * into grade;
  if found then
    insert into jkj_private.written_evaluation_events(attempt_id,event,snapshot)
      values(grade.attempt_id,action,jsonb_build_object('revision',grade.revision,'status',grade.status));
  end if;
  return '{}'::jsonb;
end;
$$;

revoke all on function public.jkj_admin_evaluation(text,jsonb) from public, anon;
grant execute on function public.jkj_admin_evaluation(text,jsonb) to authenticated;
revoke all on function public.jkj_worker_evaluation(text,jsonb) from public, anon, authenticated;
grant execute on function public.jkj_worker_evaluation(text,jsonb) to service_role;
notify pgrst, 'reload schema';
commit;
