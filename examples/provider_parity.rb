# frozen_string_literal: true

# Provider Parity: a ticket triager should not care whose model reads
# the ticket. In agentic 0.4 an LlmClient call goes straight through a
# RubyLLM chat, so the provider is one keyword on LlmConfig - the
# messages, the output schema and the parsed answer stay the same.
# Here one `complete` call, one schema, one ticket, is answered by
# Anthropic's Messages API and by OpenAI's Responses API. Each request
# leaves in its provider's own wire shape (key header, schema field,
# endpoint) and comes back as the same Ruby hash.
#
# The providers are the stand-ins: WebMock stubs at offline .test hosts,
# replying in each API's real response shape. RubyLLM's request
# builders and parsers and agentic's LlmClient are the real code.
#
#   bundle exec ruby examples/provider_parity.rb
#
# Runs offline; exits 1 unless both providers' answers parse to the
# same schema shape, each request used its provider's wire format, and
# stats.model names the model each provider says answered.

require "bundler/setup"
require "agentic"
require "webmock"
require "json"

Agentic.logger.level = :fatal
WebMock.enable!
WebMock.disable_net_connect!

SEEN = {} # provider => the request as it left
def reply(provider, body)
  WebMock.stub_request(:post, %r{\Ahttps://#{provider}\.example\.test/}).to_return do |request|
    SEEN[provider] = {path: request.uri.path, headers: request.headers, body: JSON.parse(request.body)}
    {status: 200, headers: {"Content-Type" => "application/json"}, body: body.to_json}
  end
end

reply("anthropic", id: "msg_01", type: "message", role: "assistant", model: "claude-sonnet-4-5-20250929",
  content: [{type: "text", text: {category: "billing", urgency: 4, summary: "Charged twice for one order"}.to_json}],
  stop_reason: "end_turn", usage: {input_tokens: 88, output_tokens: 21})
reply("openai", id: "resp_01", object: "response", status: "completed", model: "gpt-4o-2024-08-06",
  output: [{type: "message", id: "msg_02", role: "assistant", status: "completed",
            content: [{type: "output_text", annotations: [],
                       text: {category: "billing", urgency: 5, summary: "Double charge on order 7"}.to_json}]}],
  usage: {input_tokens: 74, output_tokens: 18, total_tokens: 92})

Agentic.configure do |c|
  c.access_token = "offline-openai"
  c.api_base_url = "https://openai.example.test/v1"
  c.ruby_llm do |r|
    r.anthropic_api_key = "offline-anthropic"
    r.anthropic_api_base = "https://anthropic.example.test"
  end
end

TRIAGE = Agentic::StructuredOutputs::Schema.new("triage") do |s|
  s.string :category, enum: %w[billing shipping account other]
  s.number :urgency
  s.string :summary
end
TICKET = [{role: "system", content: "Triage the support ticket. Urgency is 1-5."},
  {role: "user", content: "I was charged TWICE for order 7 and my rent is due. Fix this now."}]

answers = {anthropic: "claude-sonnet-4-5", openai: "gpt-4o"}.to_h do |provider, model|
  client = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: model, provider: provider))
  [provider, client.complete(TICKET, output_schema: TRIAGE, fail_on_error: true)]
end

puts "PROVIDER PARITY (one call, one schema, two providers)"
puts
answers.each do |provider, response|
  wire = SEEN[provider.to_s]
  puts "  #{provider}: #{response.content.inspect}"
  puts "    answered by #{response.stats.model}; #{response.stats.total_tokens} tokens; sent to #{wire[:path]}"
end
puts

anthropic, openai = SEEN.values_at("anthropic", "openai")
shape = ->(content) { content.to_h { |key, value| [key, value.class] } }
failures = []
answers.each do |provider, response|
  failures << "#{provider} did not succeed" unless response.successful?
  failures << "#{provider} broke the schema" unless response.content.keys.sort == %w[category summary urgency]
end
failures << "the two answers differ in shape" unless shape.call(answers[:anthropic].content) == shape.call(answers[:openai].content)
failures << "anthropic's model not reported" unless answers[:anthropic].stats.model == "claude-sonnet-4-5-20250929"
failures << "openai's model not reported" unless answers[:openai].stats.model == "gpt-4o-2024-08-06"
failures << "anthropic tokens wrong" unless answers[:anthropic].stats.total_tokens == 109
failures << "anthropic wire shape wrong" unless anthropic && anthropic[:path] == "/v1/messages" &&
  anthropic[:headers]["X-Api-Key"] == "offline-anthropic" && anthropic[:body].dig("output_config", "format", "type") == "json_schema"
failures << "openai wire shape wrong" unless openai && openai[:path] == "/v1/responses" &&
  openai[:headers]["Authorization"] == "Bearer offline-openai" && openai[:body].dig("text", "format", "strict") == true
failures << "unset penalties were sent" if [anthropic, openai].compact.any? { |w| w[:body].key?("frequency_penalty") }

puts "  what changed between the two calls: the provider keyword and the"
puts "  model name. what didn't: the messages, the schema, the parse, the"
puts "  Ruby hash you get back, and the receipt (stats.model names the"
puts "  dated build each provider says answered). the wire formats are"
puts "  nothing alike - a key header and output_config on one side, a"
puts "  bearer token and a strict text.format on the other - and that is"
puts "  RubyLLM's job now, not agentic's. the two models even disagree on"
puts "  urgency (4 vs 5); parity is about the contract, not the opinion."
puts "  failures: #{failures.empty? ? "none" : failures.join("; ")}"
exit(failures.empty? ? 0 : 1)
