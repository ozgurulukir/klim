# frozen_string_literal: true

require "fileutils"
require "json"

module AuditManager
  class Config
    ROOT_DIR = File.expand_path("../..", __dir__)
    DEFAULT_TIMEOUT_SEC = 300
    DEFAULT_CRON_EXPR = "0 2 * * *"

    attr_reader :root_dir, :data_dir

    def initialize(root_dir: ROOT_DIR, data_dir: nil)
      @root_dir = File.expand_path(root_dir)
      explicit = data_dir.to_s.strip
      @data_dir =
        if !explicit.empty?
          File.expand_path(explicit)
        else
          Platform.default_data_dir
        end
    end

    def jobs_file = File.join(data_dir, "jobs.json")
    def prompts_file = File.join(data_dir, "prompts.json")
    def scripts_dir = File.join(data_dir, "scripts")
    def reports_dir = File.join(data_dir, "reports")
    def locks_dir = File.join(data_dir, "locks")
    def logs_dir = File.join(data_dir, "logs")
    def history_file = File.join(data_dir, "history.jsonl")
    def default_runner_script_path = File.join(root_dir, "bin", "default_agent_runner.sh")

    def default_agent_type
      env_type = ENV["AUDIT_DEFAULT_AGENT_TYPE"].to_s.strip
      AgentRegistry.valid?(env_type) ? env_type : "agy"
    end

    def default_agent_bin
      env_bin = ENV["AUDIT_DEFAULT_AGENT_BIN"] || ENV["AUDIT_DEFAULT_AGY_BIN"]
      env_bin && !env_bin.strip.empty? ? env_bin.strip : AgentRegistry.default_bin_for(default_agent_type)
    end

    alias default_agy_bin default_agent_bin

    def default_audit_prompt
      <<~PROMPT
        Bu yerel depoda YALNIZCA salt-okunur (read-only) bir denetim yap.
        KESİNLİKLE dosya silme, dosya değiştirme, git commit/reset/clean veya dış ağ işlemi yapma.

        Aşağıdaki denetim kriterlerini incele:
        1. Git çalışma ağacı durumu: kirli dosyalar, untracked dosyalar, unutulmuş geçici dosyalar.
        2. Büyük veya eski artefaktlar (log, arşiv, derleme çıktısı vb.).
        3. Kod içindeki TODO / FIXME / HACK yığılmaları.
        4. Dokümantasyon (README), test klasörleri ve proje yapı bütünlüğü.

        Çıktıyı yalnızca aşağıdaki Markdown formatında üret:
        # Repo Denetim Raporu
        ## Özet Tablosu
        | Kategori | Durum | Bulgu Sayısı | Not |
        |---|---|---|---|
        ## Detaylı Bulgular
        ## Öncelikli Aksiyon Önerileri
      PROMPT
    end

    def default_inline_script
      File.read(default_runner_script_path)
    end

    def ensure_directories!
      [data_dir, scripts_dir, reports_dir, locks_dir, logs_dir].each do |dir|
        FileUtils.mkdir_p(dir)
      end
    end

    def bootstrap!
      ensure_directories!
      return if File.exist?(jobs_file)

      default_job_id = "sample-local-audit"
      script_path = File.join(scripts_dir, "#{default_job_id}.sh")
      File.write(script_path, default_inline_script)
      File.chmod(0o755, script_path)

      sample_jobs = [
        {
          "id" => default_job_id,
          "name" => "Örnek Yerel Depo Denetimi",
          "enabled" => true,
          "repo_dir" => root_dir,
          "agent_type" => default_agent_type,
          "agent_bin" => default_agent_bin,
          "agent_model" => "",
          "agent_args" => "",
          "agy_bin" => default_agent_bin,
          "audit_prompt" => default_audit_prompt,
          "source_type" => "inline",
          "script_path" => script_path,
          "timeout_sec" => DEFAULT_TIMEOUT_SEC,
          "report_dir" => reports_dir,
          "cron_expr" => DEFAULT_CRON_EXPR
        }
      ]

      File.write(jobs_file, JSON.pretty_generate(sample_jobs) + "\n")
    end
  end
end
