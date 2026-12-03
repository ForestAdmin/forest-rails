module ForestLiana
  class StatGetter < BaseGetter
    attr_accessor :record

    def initialize(resource, params, forest_user)
      @resource = resource
      @params = params
      @user = forest_user

      validate_params
      compute_includes
    end

    def validate_params
      if @params.key?(:aggregator) && !%w[count sum avg max min].include?(@params[:aggregator].downcase)
        raise ForestLiana::Errors::HTTP422Error.new('Invalid aggregate function')
      end
    end

    def get_resource
      super
      @resource.reorder('')
    end

    # The chart's filter, parsed apart on records the collection's scope already restricts, so a
    # related record hidden by its own scope reads as empty there while that scope keeps its meaning.
    def filter_parser_for(resource)
      context = @params['contextVariables']
      resource = ScopeManager.apply_scopes_on_records(resource, @user, @resource.name, @params[:timezone], context)
      filter = ScopeManager.inject_context_variables(@params[:filter], @user, context) if @params[:filter]
      FiltersParser.new(filter.presence, resource, @params[:timezone], @params, user: @user)
    end
  end
end
