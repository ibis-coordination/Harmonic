# typed: false

module Api::V1
  class OptionsController < BaseController
    # Read-only API: index and show inherited from BaseController.
    # Writes go through the markdown UI action routes — see /help/markdown-ui.

    private

    def current_resource
      current_scope.find_by(id: params[:id])
    end
  end
end
