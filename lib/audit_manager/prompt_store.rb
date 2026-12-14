# frozen_string_literal: true

require "json"
require "fileutils"
require "time"

module AuditManager
  # Manages reusable task prompts stored atomically in data/prompts.json.
  class PromptStore
    PROMPT_ID_REGEX = /\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/

    def initialize(config)
      @config = config
      bootstrap!
    end

    def bootstrap!
      @config.ensure_directories!
      return if File.exist?(@config.prompts_file)

      now = Time.now.iso8601
      defaults = I18n.locale == "tr" ? default_prompts_tr(now) : default_prompts_en(now)

      with_lock do
        write_prompts!(defaults) unless File.exist?(@config.prompts_file)
      end
    end

    def default_prompts_en(now)
      [
        {
          "id" => "repo-audit",
          "title" => "Repository Audit",
          "description" => "Read-only audit covering Git working tree, large files, TODO/FIXMEs, and docs integrity.",
          "content" => @config.default_audit_prompt,
          "updated_at" => now
        },
        {
          "id" => "weekly-changes",
          "title" => "Weekly Change Summary",
          "description" => "Summarizes the last 7 days of Git commit history and changed files.",
          "content" => <<~PROMPT,
            Perform a READ-ONLY review of the last 7 days of Git commits and changed files in this repository.
            DO NOT modify files or create commits.

            Output in Markdown format:
            # Weekly Change Summary
            ## Highlights
            ## Areas Requiring Review
            ## Suggested Next Steps
          PROMPT
          "updated_at" => now
        },
        {
          "id" => "security-check",
          "title" => "Security & Dependencies",
          "description" => "Scans for hardcoded secrets, injection patterns, and lockfile risks.",
          "content" => <<~PROMPT,
            Perform a READ-ONLY security and dependency scan on this repository. Do not modify any files.

            Inspect:
            1. Hardcoded secrets, tokens, or password risks.
            2. Unsafe command execution, path traversal, or injection patterns.
            3. Notable outdated or risky dependencies in lockfiles (Gemfile.lock, package-lock.json, go.sum, etc.).

            Produce a Markdown report with a prioritized findings table.
          PROMPT
          "updated_at" => now
        },
        {
          "id" => "docs-sync",
          "title" => "Documentation Sync Check",
          "description" => "Compares README and docs/ against source code to report drift.",
          "content" => <<~PROMPT,
            Perform a READ-ONLY comparison of README, docs/, and configuration guides against the current source code.

            Report:
            1. Sections that have drifted from the code.
            2. Missing setup or usage steps.
            3. Concrete improvement suggestions.
          PROMPT
          "updated_at" => now
        }
      ]
    end

    def default_prompts_tr(now)
      [
        {
          "id" => "repo-audit",
          "title" => "Repo Denetimi",
          "description" => "Git çalışma ağacı, büyük dosyalar, TODO/FIXME ve dokümantasyon bütünlüğü için salt-okunur denetim.",
          "content" => @config.default_audit_prompt,
          "updated_at" => now
        },
        {
          "id" => "weekly-changes",
          "title" => "Haftalık Değişiklik Özeti",
          "description" => "Son 7 günün git commit geçmişini ve değişen dosyaları özetler.",
          "content" => <<~PROMPT,
            Bu depodaki son 7 günün git commit geçmişini ve değişen dosyaları salt-okunur olarak incele.
            KESİNLİKLE dosya değiştirme veya commit atma.

            Çıktıyı Markdown formatında üret:
            # Haftalık Değişiklik Özeti
            ## Öne Çıkan Değişiklikler
            ## Riskli veya İncelenmesi Gereken Alanlar
            ## Sonraki Adım Önerileri
          PROMPT
          "updated_at" => now
        },
        {
          "id" => "security-check",
          "title" => "Güvenlik & Bağımlılık",
          "description" => "Hardcoded gizli anahtar, enjeksiyon desenleri ve kilit dosyası risklerini tarar.",
          "content" => <<~PROMPT,
            Bu depoda YALNIZCA salt-okunur olarak güvenlik ve bağımlılık taraması yap. Hiçbir dosyayı değiştirme.

            Kontrol et:
            1. Hardcoded gizli anahtar, token veya parola riski.
            2. Güvensiz komut çalıştırma, path traversal veya enjeksiyon desenleri.
            3. Kilit dosyalarında (Gemfile.lock, package-lock.json, go.sum vb.) dikkat çeken eski/riskli paketler.

            Çıktıyı öncelik tablosu içeren Markdown raporu olarak üret.
          PROMPT
          "updated_at" => now
        },
        {
          "id" => "docs-sync",
          "title" => "Dokümantasyon Kontrolü",
          "description" => "README ve docs/ belgelerini kaynak kodla karşılaştırıp güncellik boşluklarını raporlar.",
          "content" => <<~PROMPT,
            Bu depodaki README, docs/ ve yapılandırma belgelerini kaynak kodla karşılaştırarak salt-okunur güncellik kontrolü yap.

            Raporla:
            1. Kodla uyumsuz veya eskimeye başlamış bölümler.
            2. Eksik kurulum/kullanım adımları.
            3. Somut iyileştirme önerileri.
          PROMPT
          "updated_at" => now
        }
      ]
    end

    def all
      return [] unless File.exist?(@config.prompts_file)

      JSON.parse(File.read(@config.prompts_file))
    rescue JSON::ParserError
      []
    end

    def find(prompt_id)
      all.find { |p| p["id"] == prompt_id }
    end

    def save(attrs, creating: false)
      prompt = normalize_and_validate(attrs)

      with_lock do
        prompts = all
        idx = prompts.index { |p| p["id"] == prompt["id"] }
        if creating && idx
          raise ValidationError, "Cannot create prompt '#{prompt["id"]}' because it already exists. To fix, choose a unique prompt ID."
        end

        if idx
          prompts[idx] = prompt
        else
          prompts << prompt
        end

        write_prompts!(prompts)
      end

      prompt
    end

    def delete(prompt_id)
      validate_id!(prompt_id)

      with_lock do
        prompts = all
        removed = prompts.reject! { |p| p["id"] == prompt_id }
        return false unless removed

        write_prompts!(prompts)
        true
      end
    end

    private

    def normalize_and_validate(attrs)
      id = attrs["id"].to_s.strip
      validate_id!(id)

      title = attrs["title"].to_s.strip
      raise ValidationError, "Cannot save prompt because title is empty. To fix, enter a prompt title." if title.empty?

      content = attrs["content"].to_s.gsub("\r\n", "\n")
      raise ValidationError, "Cannot save prompt because content is empty. To fix, enter prompt instructions." if content.strip.empty?
      content += "\n" unless content.end_with?("\n")

      description = attrs["description"].to_s.strip

      {
        "id" => id,
        "title" => title,
        "description" => description,
        "content" => content,
        "updated_at" => Time.now.iso8601
      }
    end

    def validate_id!(prompt_id)
      return if prompt_id.is_a?(String) && prompt_id.match?(PROMPT_ID_REGEX)

      raise ValidationError, "Cannot use prompt ID '#{prompt_id}' because it contains invalid characters. To fix, use only letters, digits, '-' or '_'."
    end

    def write_prompts!(prompts)
      @config.ensure_directories!
      tmp = "#{@config.prompts_file}.tmp.#{Process.pid}"
      File.write(tmp, JSON.pretty_generate(prompts) + "\n")
      File.rename(tmp, @config.prompts_file)
    end

    def with_lock
      @config.ensure_directories!
      lock_path = File.join(@config.locks_dir, "_prompts_store.lock")
      File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
        f.flock(File::LOCK_EX)
        yield
      ensure
        f.flock(File::LOCK_UN)
      end
    end
  end
end
