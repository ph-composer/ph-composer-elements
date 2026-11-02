# frozen_string_literal: true

# Refuses console output from shipped code. A token that reaches `puts`, `p` or `$stdout` lands in
# the Ruby Console and any crash report, so the extension prints nothing but install.rb's `warn`
# diagnostics, which are fixed strings.

ROOT = File.expand_path("..", __dir__)
PATTERN = /(^|[^.\w])(puts|print|printf|pp|p|putc|display)(\(|\s+[^=\s])|\$std(out|err)|STD(OUT|ERR)/.freeze
WARN_ALLOWED = ["ph_composer_elements/install.rb"].freeze

offences = []
files = [File.join(ROOT, "ph_composer_elements.rb")] + Dir[File.join(ROOT, "ph_composer_elements", "**", "*.rb")]
files.sort.each do |path|
  relative = path.delete_prefix("#{ROOT}/")
  File.readlines(path).each_with_index do |line, index|
    next if line.lstrip.start_with?("#")

    code = line
    offences << "#{relative}:#{index + 1}" if PATTERN.match?(code)
    offences << "#{relative}:#{index + 1}" if code.match?(/\bwarn\b/) && !WARN_ALLOWED.include?(relative)
  end
end

if offences.empty?
  puts "surfaces: ok (#{files.length} files)"
else
  warn "surfaces: console output in shipped code:\n  #{offences.join("\n  ")}"
  exit 1
end
