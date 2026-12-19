# Fails to compile when `require "joobq"` loads JoobQ Pro. Pro is opt-in (`require "joobq/pro"`, src/pro.cr):
# src/joobq.cr requires everything under src/joobq/, so nothing of Pro may be put there.
#
#     crystal build --no-codegen scripts/check_core_only.cr
require "../src/joobq"

{% if @top_level.has_constant?("JoobQPro") %}
  {% raise "require \"joobq\" defined JoobQPro: Pro must stay behind require \"joobq/pro\"" %}
{% end %}
