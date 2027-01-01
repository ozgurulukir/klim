# frozen_string_literal: true

# Syncs documentation pages from a master branch checkout into the Nanoc
# content directory of the docs-site branch.
#
# For each page it:
#   1. Reads docs/<page>.md (EN) and docs/<page>.tr.md (TR) from master.
#   2. Drops the GitHub language-switcher line ("English | [Türkçe](...)").
#   3. Rewrites relative links to site routes (/docs/<slug>/, /tr/docs/<slug>/)
#      and links to repo files (../X) to absolute GitHub URLs.
#   4. Prepends Nanoc frontmatter (title, category, order, source_doc, ...).
#
# It also syncs docs/screenshots/*.png to content/assets/screenshots/ and
# bumps project_version in nanoc.yaml to the gem version on master.
#
# Usage: ruby lib/sync_docs.rb /path/to/master/checkout

require 'fileutils'

master_arg = ARGV[0] || abort("Usage: ruby lib/sync_docs.rb /path/to/master/checkout")
SITE_ROOT = File.expand_path(File.join(__dir__, '..'))
CONTENT_DIR = File.join(SITE_ROOT, 'content')
REPO_URL = 'https://github.com/ozgurulukir/klim'
DEFAULT_BRANCH = 'master'

# Site page metadata. order controls sidebar position inside each category.
# source = master docs basename without extension; slug = site route segment.
PAGES = [
  { source: 'getting-started', slug: 'getting-started', order: 1,
    en: { title: 'Getting Started', category: 'Start',
          description: 'Step-by-step setup from installation to your first headless job, report, and user-level schedule.' },
    tr: { title: 'Hızlı Başlangıç', category: 'Başlangıç',
          description: 'Kurulumdan ilk headless işe, rapora ve kullanıcı seviyesi zamanlamaya adım adım rehber.' } },
  { source: 'use-cases', slug: 'use-cases', order: 2,
    en: { title: 'Use Cases', category: 'Guides',
          description: 'Practical workflows for nightly audits, multi-agent chains, isolated worktree fixes, and Web UI drafting.' },
    tr: { title: 'Kullanım Senaryoları', category: 'Rehberler',
          description: 'Gece denetimleri, çoklu agent zincirleri, izole worktree düzeltmeleri ve Web UI taslak akışları.' } },
  { source: 'architecture', slug: 'architecture', order: 3,
    en: { title: 'Architecture', category: 'Explanation',
          description: 'Core components, execution modes, locking, process-group timeouts, and security boundaries.' },
    tr: { title: 'Mimari', category: 'Mimari',
          description: 'Bileşenler, çalıştırma modları, flock kilitleme, süreç grubu zaman aşımı ve güvenlik sınırları.' } },
  { source: 'chain-patterns', slug: 'chain-patterns', order: 4,
    en: { title: 'Chain Patterns', category: 'Guides',
          description: 'Linear chain patterns for per-issue waves, repo-wide sweeps, and verification loops using the klim-handoff envelope.' },
    tr: { title: 'Zincir Desenleri', category: 'Rehberler',
          description: 'Issue başına dalgalar, depo geneli taramalar ve doğrulama döngüleri için klim-handoff zarfıyla lineer zincir desenleri.' } },
  { source: 'api-and-data-contracts', slug: 'cli-and-api', order: 5,
    en: { title: 'CLI & API Reference', category: 'Reference',
          description: 'CLI commands, JSON/NDJSON contracts, exit codes, HTTP endpoints, and JSON/JSONL schemas.' },
    tr: { title: 'CLI ve API Referansı', category: 'Referans',
          description: 'CLI komutları, JSON/NDJSON kontratları, çıkış kodları, HTTP uç noktaları ve veri şemaları.' } },
  { source: 'config-reference', slug: 'configuration', order: 6,
    en: { title: 'Configuration', category: 'Reference',
          description: 'Environment variables, script variables, fixed defaults, and OS user data directory layout.' },
    tr: { title: 'Yapılandırma', category: 'Referans',
          description: 'Ortam değişkenleri, betik değişkenleri, sabit varsayılanlar ve kullanıcı veri dizini düzeni.' } },
  { source: 'runbook', slug: 'runbook', order: 7,
    en: { title: 'Runbook', category: 'Operations',
          description: 'Diagnostics, OS-native scheduler management, troubleshooting, interrupt behavior, and agent trust permissions.' },
    tr: { title: 'Runbook', category: 'Operasyon',
          description: 'Tanılama, kullanıcı seviyesi zamanlayıcı yönetimi, sorun giderme ve agent güven izinleri.' } }
].freeze

LANG_SWITCHER = /\A\s*(English \| \[Türkçe\]\([^)]*\)|\[English\]\([^)]*\) \| Türkçe)\s*\z/

SLUG_BY_SOURCE = PAGES.to_h { |p| [p[:source], p[:slug]] }.freeze

# Rewrites a single markdown link target to its site route or absolute URL.
# Returns the target unchanged when no rule applies.
def rewrite_target(target, warnings)
  return target if target.match?(%r{\A(?:https?:|mailto:|#)})

  if (m = target.match(%r{\A\.\./(.+)\z}))
    # Repo file outside docs/ (e.g. ../skills/klim/SKILL.md, ../CONTRIBUTING.md)
    return "#{REPO_URL}/blob/#{DEFAULT_BRANCH}/#{m[1]}"
  end

  if (m = target.match(/\A([\w-]+?)(\.tr)?\.md(#[^ ]*)?\z/))
    slug = SLUG_BY_SOURCE[m[1]]
    unless slug
      warnings << "no site page mapped for link target: #{target}"
      return target
    end
    route = m[2] ? "/tr/docs/#{slug}/" : "/docs/#{slug}/"
    return route + (m[3] || '')
  end

  if (m = target.match(%r{\Ascreenshots/([\w.-]+\.png)\z}))
    return "/assets/screenshots/#{m[1]}"
  end

  warnings << "unhandled relative link target: #{target}"
  target
end

def transform_body(body, warnings)
  lines = body.split("\n", -1)
  out = []
  skip_blank = false

  lines.each do |line|
    if LANG_SWITCHER.match?(line)
      skip_blank = true # drop one blank line after the switcher as well
      next
    end
    if skip_blank
      skip_blank = false
      next if line.strip.empty?
    end

    out << line.gsub(/\[([^\]]*)\]\(([^)]+)\)/) do
      text = Regexp.last_match(1)
      target = Regexp.last_match(2)
      "[#{text}](#{rewrite_target(target, warnings)})"
    end
  end

  out.join("\n")
end

def frontmatter(page, lang, source_doc)
  meta = page.fetch(lang)
  +<<~YAML
    ---
    title: #{meta[:title]}
    description: #{meta[:description]}
    category: #{meta[:category]}
    order: #{page[:order]}
    lang: #{lang}
    kind: doc
    source_doc: #{source_doc}
    ---
  YAML
end

# Nanoc loads every lib/**/*.rb file at startup, so all executable code must
# stay behind this guard.
if __FILE__ == $PROGRAM_NAME
  master_arg = ARGV[0] || abort("Usage: ruby lib/sync_docs.rb /path/to/master/checkout")
  docs_dir = File.join(File.expand_path(master_arg), 'docs')
  abort("docs directory not found: #{docs_dir}") unless Dir.exist?(docs_dir)

  warnings = []

  # --- documentation pages -------------------------------------------------
  PAGES.each do |page|
    [[:en, '', 'docs'], [:tr, '.tr', 'tr/docs']].each do |lang, src_suffix, dest_dir|
      src = File.join(docs_dir, "#{page[:source]}#{src_suffix}.md")
      unless File.exist?(src)
        warnings << "missing source document: docs/#{page[:source]}#{src_suffix}.md"
        next
      end

      body = transform_body(File.read(src, encoding: 'utf-8'), warnings)
      source_doc = "docs/#{page[:source]}#{src_suffix}.md"
      content = frontmatter(page, lang, source_doc) + body

      dest = File.join(CONTENT_DIR, dest_dir, "#{page[:slug]}.md")
      FileUtils.mkdir_p(File.dirname(dest))
      File.write(dest, content, mode: 'w:utf-8')
      puts "synced #{source_doc} -> content/#{dest_dir}/#{page[:slug]}.md"
    end
  end

  # --- screenshots ---------------------------------------------------------
  src_shots = Dir[File.join(docs_dir, 'screenshots', '*.png')].sort
  dest_shots = File.join(CONTENT_DIR, 'assets', 'screenshots')
  FileUtils.mkdir_p(dest_shots)
  src_shots.each do |shot|
    FileUtils.cp(shot, dest_shots)
    puts "copied screenshot #{File.basename(shot)}"
  end

  # --- project version -----------------------------------------------------
  master_root = File.expand_path(master_arg)
  version_file = File.join(master_root, 'lib', 'audit_manager', 'version.rb')
  if File.exist?(version_file)
    version = File.read(version_file).match(/VERSION\s*=\s*"([^"]+)"/)&.captures&.first
    if version
      nanoc_yaml = File.join(SITE_ROOT, 'nanoc.yaml')
      yaml = File.read(nanoc_yaml)
      if yaml.sub!(/^project_version: ".*"$/, %(project_version: "#{version}"))
        File.write(nanoc_yaml, yaml)
        puts "project_version -> #{version}"
      else
        warnings << 'project_version line not found in nanoc.yaml'
      end
    else
      warnings << 'could not parse version from lib/audit_manager/version.rb'
    end
  else
    warnings << 'lib/audit_manager/version.rb not found on master checkout'
  end

  # --- report --------------------------------------------------------------
  warn(warnings.uniq.join("\n")) unless warnings.empty?
  puts 'sync_docs: done'
end
