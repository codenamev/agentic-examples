# frozen_string_literal: true

# Model Receipts: "what did that run cost, and who answered?" is a
# question for the record, not for memory. agentic (since 0.3.0)
# hands each task's GenerationStats to its TaskResult (#stats), and the
# ExecutionJournal writes the tokens AND the model that answered on
# every task_succeeded line - the model as the provider named it, so
# an alias like "scripted-mini" comes back as the dated build that
# actually ran. Replay the journal tomorrow and the receipts are there.
#
# Two honesty rules ride along. A response with no usage block is
# journaled with no token fields - unknown is not free, so it is left
# out of the total rather than counted as zero. And since 0.5 a failed
# task's line names a model too - but only the one the agent was
# configured with, because no reply arrived to name a dated build.
#
# The provider is the stand-in: a scripted endpoint (WebMock, at an
# unroutable .test host). The Agent, LlmClient, RubyLLM chat, the
# orchestrator and the journal are the real stack.
#
#   bundle exec ruby examples/model_receipts.rb
#
# Runs offline; exits 1 unless the replayed journal names each model
# and token count as the provider reported it, and leaves unknowns out.

require "bundler/setup"
require "agentic"
require "ruby_llm"
require "webmock"
require "json"
require "tmpdir"

Agentic.logger.level = :fatal
WebMock.enable!
WebMock.disable_net_connect!

# What the provider will report, per model alias the client asked for
PROVIDER = {
  "scripted-mini" => {dated: "scripted-mini-2026-11-04", usage: {input_tokens: 210, output_tokens: 40, total_tokens: 250}},
  "scripted-large" => {dated: "scripted-large-2026-10-15", usage: {input_tokens: 900, output_tokens: 300, total_tokens: 1200}},
  "scripted-quiet" => {dated: "scripted-quiet-2026-09-30", usage: nil}, # reports no usage at all
  "scripted-gone" => {status: 404}                                     # retired model
}

WebMock.stub_request(:post, %r{\Ahttps://llm\.example\.test/v1/}).to_return do |request|
  asked = JSON.parse(request.body)["model"]
  reply = PROVIDER.fetch(asked)
  next {status: reply[:status], body: {error: {message: "model #{asked} not found"}}.to_json} if reply[:status]

  body = {id: "r-#{asked}", object: "response", model: reply[:dated], status: "completed",
          output: [{type: "message", id: "m1", role: "assistant",
                    content: [{type: "output_text", text: "done by #{reply[:dated]}"}]}]}
  body[:usage] = reply[:usage] if reply[:usage]
  {status: 200, headers: {"Content-Type" => "application/json"}, body: body.to_json}
end

Agentic.configure do |c|
  c.access_token = "offline"
  c.api_base_url = "https://llm.example.test/v1"
end

def agent_on(model)
  Agentic::Agent.build do |a|
    a.name = model
    a.instructions = "Do the task."
    a.llm_client = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: model, provider: :openai))
  end
end

journal_path = File.join(Dir.mktmpdir, "receipts.jsonl")
journal = Agentic::ExecutionJournal.new(path: journal_path)
orchestrator = Agentic::PlanOrchestrator.new(concurrency_limit: 1,
  retry_policy: {max_retries: 0, retryable_errors: []}, lifecycle_hooks: journal.lifecycle_hooks)
jobs = {"summarize the changelog" => "scripted-mini", "draft the migration guide" => "scripted-large",
        "title the release" => "scripted-quiet", "translate the notes" => "scripted-gone"}
ids = jobs.to_h do |description, model|
  task = Agentic::Task.new(description: description,
    agent_spec: {"name" => model, "instructions" => "scripted provider behind a real RubyLLM chat"})
  orchestrator.add_task(task, agent: agent_on(model))
  [model, task.id]
end
orchestrator.execute_plan

# A different day, a different process: only the journal survives.
state = Agentic::ExecutionJournal.replay(path: journal_path)

puts "MODEL RECEIPTS (replayed from #{File.basename(journal_path)})"
puts
ROW = "  %-26s %-15s %-26s %s"
puts format(ROW, "task", "asked for", "answered by", "tokens")
jobs.each do |description, model|
  id = ids[model]
  answered = state.models[id] || "(unknown)"
  answered += " (failed)" if state.failed_task_ids.include?(id)
  tokens = state.tokens[id]&.fetch(:total_tokens) || "unknown"
  puts format(ROW, description, model, answered, tokens)
end
puts
puts "  journal total: #{state.total_tokens} tokens across #{state.tokens.size} tasks that reported usage"
puts "  journal cost: #{state.total_cost.inspect} (RubyLLM can't price a scripted model)"
puts

failures = []
%w[scripted-mini scripted-large].each do |model|
  id = ids[model]
  failures << "#{model}: model not recorded as answered" unless state.models[id] == PROVIDER[model][:dated]
  failures << "#{model}: tokens wrong" unless state.tokens.dig(id, :total_tokens) == PROVIDER[model][:usage][:total_tokens]
end
failures << "quiet model's tokens journaled as a number" if state.tokens.key?(ids["scripted-quiet"])
failures << "quiet model still names its model" unless state.models[ids["scripted-quiet"]] == PROVIDER["scripted-quiet"][:dated]
failures << "total should be 1450, unknown left out" unless state.total_tokens == 1450
failures << "retired model should have failed" unless state.failed_task_ids.include?(ids["scripted-gone"])
failures << "failed task should name its configured model, not a build" unless state.models[ids["scripted-gone"]] == "scripted-gone"
failures << "an unpriceable model was given a cost" unless state.total_cost.nil?

puts "  read the receipts: the client asked for aliases and the journal"
puts "  recorded the dated builds that answered - the version you can"
puts "  reproduce, and the one to blame. 'title the release' really ran"
puts "  (its model is named) but its provider sent no usage, so it adds"
puts "  nothing to the total instead of adding a fake zero; cost is nil,"
puts "  not $0, for the same reason. the failed task names the alias it"
puts "  was configured with, since no reply named a build - enough for"
puts "  per-model failure counts (the ledger's input), and honest about"
puts "  what it doesn't know."
puts "  failures: #{failures.empty? ? "none" : failures.join("; ")}"
exit(failures.empty? ? 0 : 1)
