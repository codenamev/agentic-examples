# frozen_string_literal: true

# Live Goal Planner: the step every offline example skips, run for real.
# You hand agentic a GOAL in plain language; TaskPlanner asks an LLM to
# break it into tasks - each with an agent spec (name, purpose,
# instructions) - and PlanOrchestrator then executes that generated plan
# with real agents built by DefaultAgentProvider, one LLM call per task.
# Nothing here is stubbed: the plan you watch being made is the plan
# that runs. Recorded once with a real key (bin/record), then replayed
# deterministically from examples/cassettes/ - CI never needs credentials.
#
#   bundle exec ruby examples/live_goal_planner.rb
#
# Replays offline from its cassette; exits 1 unless the LLM produced a
# plan of 2+ tasks with complete agent specs and every task executed to
# completion. Before the first recording it explains itself and exits 0.

require "bundler/setup"
require "agentic"
require "vcr"
require "json"

Agentic.logger.level = :fatal

NAME = File.basename(__FILE__, ".rb")
CASSETTES = File.expand_path("cassettes", __dir__)
RECORDING = ENV["RECORD"] == "1"
# LIVE_CASSETTE=openrouter picks a second recording (<name>_openrouter.yml);
# without it, replay uses <name>.yml, or else the first variant there is
VARIANT = ENV["LIVE_CASSETTE"].to_s
CASSETTE = if !VARIANT.empty? then "#{NAME}_#{VARIANT}"
elsif RECORDING || File.exist?(File.join(CASSETTES, "#{NAME}.yml")) then NAME
else Dir[File.join(CASSETTES, "#{NAME}_*.yml")].min.then { |f| f ? File.basename(f, ".yml") : NAME }
end

unless RECORDING || File.exist?(File.join(CASSETTES, "#{CASSETTE}.yml"))
  puts "LIVE GOAL PLANNER - not yet recorded"
  puts
  puts "  this example drives real LLM calls through the full stack:"
  puts "  goal -> TaskPlanner -> generated tasks -> real agents -> results."
  puts "  record it once (the only step that needs a key):"
  puts "    OPENAI_ACCESS_TOKEN=... bin/record #{NAME}   # or any RubyLLM provider:"
  puts "    ANTHROPIC_API_KEY=... AGENTIC_PROVIDER=anthropic AGENTIC_MODEL=claude-sonnet-5-5 bin/record #{NAME}"
  puts "  after that every run replays the recording, offline, byte-for-byte."
  exit 0
end

# Any provider RubyLLM supports can record (AGENTIC_PROVIDER/AGENTIC_MODEL);
# the choice is kept next to the cassette so replay builds the same requests,
# with the temperature it was recorded at (none, unless the file names one)
CHOICE_PATH = File.join(CASSETTES, "#{CASSETTE}.model.json")
CHOICE = if RECORDING
  {"provider" => ENV["AGENTIC_PROVIDER"], "model" => ENV.fetch("AGENTIC_MODEL", "gpt-6-luna")}
else
  File.exist?(CHOICE_PATH) ? JSON.parse(File.read(CHOICE_PATH)) : {"model" => "gpt-6-luna"}
end
LLM = Agentic::LlmConfig.new(model: CHOICE["model"], provider: CHOICE["provider"]&.to_sym, temperature: CHOICE["temperature"])
PROVIDER_KEYS = %w[ANTHROPIC_API_KEY GEMINI_API_KEY OPENROUTER_API_KEY MISTRAL_API_KEY DEEPSEEK_API_KEY].freeze

VCR.configure do |c|
  c.cassette_library_dir = CASSETTES
  c.hook_into :webmock
  c.filter_sensitive_data("<LLM_TOKEN>") { Agentic.configuration.access_token }
  PROVIDER_KEYS.each { |env| c.filter_sensitive_data("<LLM_TOKEN>") { ENV[env] } if ENV[env] }
  c.before_record do |i|
    i.request.headers.delete_if { |name, _| %w[authorization x-api-key x-goog-api-key].include?(name.downcase) }
    # response headers can name the account (organization, project, cookies)
    i.response.headers.select! { |name, _| name.casecmp?("content-type") }
    # models quote key-shaped strings (Stripe's docs test key, say); keep
    # none. Requests too: a later task's prompt carries earlier outputs, and
    # replay rebuilds it from the redacted replies, so the bodies still match
    [i.response, i.request].each { |part| part.body = part.body.gsub(/sk_(live|test)_[A-Za-z0-9]+/, "<REDACTED_KEY>") }
  end
  # match on the whole request, body included (as JSON, since RubyLLM may
  # reorder the keys between releases): a prompt that changed since
  # the recording fails replay instead of borrowing another task's answer
  # and every recorded interaction must be used: leftovers mean the cassette
  # holds more than this run asked for
  c.default_cassette_options = {match_requests_on: [:method, :uri, :body_as_json], allow_unused_http_interactions: false}
  c.after_http_request { |request, _response| SENT << request.body.to_s }
end
SENT = [] # every request body, recorded or replayed

# replay needs no credentials - every byte of HTTP comes from the cassette
Agentic.configure do |c|
  c.access_token ||= "vcr-replay" unless RECORDING
  c.ruby_llm do |r|
    PROVIDER_KEYS.each do |env|
      key = RECORDING ? ENV[env] : "vcr-replay"
      r.public_send(:"#{env.downcase}=", key) if key
    end
  end
end
File.write(CHOICE_PATH, JSON.pretty_generate(CHOICE.compact) + "\n") if RECORDING

GOAL = "Write a launch-day smoke checklist for a small web app's checkout flow"

# the verdict leaves the block before exit, so VCR's eject can still check
# that every recorded interaction was used
verdict = VCR.use_cassette(CASSETTE, record: RECORDING ? :all : :none) do
  puts "LIVE GOAL PLANNER (goal -> plan -> agents -> results, no stubs)"
  puts
  puts "  goal: #{GOAL.inspect}"
  puts

  planner = Agentic::TaskPlanner.new(GOAL, LLM)
  planner.analyze_goal
  plan = planner.execution_plan

  puts "  the LLM broke that into #{plan.tasks.size} tasks:"
  plan.tasks.each_with_index do |t, i|
    puts "    #{i + 1}. #{t.description}"
    puts "       agent: #{t.agent.name} - #{t.agent.instructions.to_s.lines.first.to_s.strip[0, 70]}"
  end
  puts

  # concurrency 1 so replay order matches recording order exactly
  clock = 0
  started = {}
  finished = {}
  hooks = {
    before_task_execution: ->(task_id:, task:) { started[task_id] = clock += 1 },
    after_task_success: ->(task_id:, task:, result:, duration:) { finished[task_id] = clock += 1 },
    after_task_failure: ->(task_id:, task:, failure:, duration:) { finished[task_id] = clock += 1 }
  }
  orchestrator = Agentic::PlanOrchestrator.new(concurrency_limit: 1,
    retry_policy: {max_retries: 0, retryable_errors: []}, lifecycle_hooks: hooks)
  # the planner's own graph, handed over the way `agentic execute --plan`
  # does: depends_on becomes ordering, needs becomes named output wiring
  graph_error = begin
    plan.validate! && nil
  rescue Agentic::ExecutionPlan::InvalidPlanError => e
    e.message
  end
  by_id = {}
  tasks = plan.tasks.map { |defn| Agentic::Task.from_definition(defn).tap { |t| by_id[defn.id] = t if defn.id } }
  plan.tasks.zip(tasks).each do |defn, task|
    needs = defn.needs.to_h { |name, id| [name.to_sym, by_id.fetch(id)] }
    orchestrator.add_task(task, defn.depends_on.map { |id| by_id.fetch(id) },
      needs: needs.empty? ? nil : needs, on_failure: defn.on_failure.to_sym)
  end
  result = orchestrator.execute_plan(Agentic::DefaultAgentProvider.new(LLM))
  edges = plan.tasks.zip(tasks).flat_map { |defn, task| defn.dependencies.map { |id| [by_id[id], task] } }
  wired = plan.tasks.zip(tasks).flat_map do |defn, task|
    defn.needs.map { |name, id| [task, name, by_id[id]] }
  end
  # the prompt text each request carried, to find a task's own request
  strings = ->(node) {
    case node
    when Hash then node.values.flat_map(&strings)
    when Array then node.flat_map(&strings)
    else [node.to_s]
    end
  }
  prompts = SENT.map { |body| strings.call(JSON.parse(body)).join("\n") }
  sent_under_name = ->(task, name) {
    prompts.any? { |p| p.include?(task.description) && p.include?("[Inputs From Earlier Tasks]") && p.include?(%("#{name}":)) }
  }

  puts "  its graph: #{edges.size} edges, #{wired.size} of them named inputs"
  puts "    (the plan declares no needs, so no task reads a named input)" if wired.empty?
  wired.each { |task, name, upstream| puts "    #{task.description[0, 40]} <- #{name} (from #{upstream.description[0, 30]})" }
  puts
  puts "  then each task ran against a real agent (one LLM call apiece):"
  tasks.each do |t|
    line = t.output.to_s.gsub(/\s+/, " ").strip
    puts "    [#{t.status}] #{t.description[0, 50]}: #{line[0, 80]}#{"..." if line.size > 80}"
  end
  puts

  failures = []
  failures << "plan too thin (#{plan.tasks.size} tasks)" if plan.tasks.size < 2
  failures << "an agent spec came back incomplete" unless plan.tasks.all? { |t| t.agent.name && t.agent.instructions }
  failures << "plan status: #{result.status}" unless result.status == :completed
  failures << "a task produced no output" unless tasks.all? { |t| !t.output.to_s.strip.empty? }
  failures << "the planner's graph can't run: #{graph_error}" if graph_error
  edges.each do |producer, consumer|
    next if finished[producer.id] && started[consumer.id] && finished[producer.id] < started[consumer.id]
    failures << "#{consumer.description[0, 30]} ran before #{producer.description[0, 30]} finished"
  end
  wired.each do |task, name, upstream|
    failures << "#{name} did not arrive from its task" unless task.needs[name.to_sym] == upstream.output
    failures << "#{name} never reached the model's prompt" unless sent_under_name.call(task, name)
  end

  puts "  every line above came over the wire from a model: the plan, the"
  puts "  agent specs, and the outputs. the recording IS the proof - replay"
  puts "  it anywhere, keyless, and the same real run re-testifies."
  puts "  failures: #{failures.empty? ? "none" : failures.join("; ")}"
  failures.empty? ? 0 : 1
end
exit(verdict)
