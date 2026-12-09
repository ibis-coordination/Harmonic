# typed: false

module Api::V1
  class VotesController < BaseController
    # Read-only API: index and show inherited from BaseController.
    # To cast a vote, use the markdown UI action: POST /d/:id/actions/vote.

    private

    def current_resource
      current_scope.find_by(id: params[:id])
    end
  end
end
