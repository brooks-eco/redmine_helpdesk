require 'redmine'
$LOAD_PATH.unshift "#{File.dirname(__FILE__)}/lib"

require 'helpdesk_hooks'
require 'helpdesk_mailer'
require 'redmine_helpdesk/journal_patch'
require 'redmine_helpdesk/mail_handler_patch'

Redmine::Plugin.register :redmine_helpdesk do
  name 'Redmine helpdesk plugin'
  author 'Stefan Husch'
  description 'Redmine helpdesk plugin'
  version '0.0.20'
  requires_redmine version_or_higher: '5.0.0'

  project_module :issue_tracking do
    permission :treat_user_as_supportclient, {}
  end
end

# Ensure MailHandlerPatch is included after initialization
Rails.application.config.after_initialize do
  begin
    if defined?(MailHandler) && !MailHandler.included_modules.include?(RedmineHelpdesk::MailHandlerPatch)
      require_dependency 'redmine_helpdesk/mail_handler_patch'
      MailHandler.send(:include, RedmineHelpdesk::MailHandlerPatch)
      Rails.logger.info "[HelpdeskPatch] MailHandlerPatch included successfully"
    else
      Rails.logger.info "[HelpdeskPatch] MailHandler already includes patch or MailHandler undefined"
    end
  rescue => e
    Rails.logger.error "[HelpdeskPatch] Failed to include MailHandlerPatch: #{e.class} - #{e.message}"
  end
end
