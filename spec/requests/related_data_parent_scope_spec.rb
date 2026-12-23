require 'rails_helper'

describe 'Related data follows the scope of the parent collection', type: :request do
  scope = { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => 'Corsica' }] }
  token = JWT.encode({ id: 38, email: 'michael.kelso@that70.show', first_name: 'Michael',
                       last_name: 'Kelso', team: 'Operations', rendering_id: 16,
                       exp: Time.now.to_i + 2.weeks.to_i, permission_level: 'admin' },
                     ForestLiana.auth_secret, 'HS256')
  headers = { 'Accept' => 'application/json', 'Content-Type' => 'application/json',
              'Authorization' => "Bearer #{token}" }

  let(:scopes) { { 'Island' => scope, 'User' => scope } }
  let(:related_record_scopes) { scopes.keys }
  let!(:in_scope) { Island.create!(name: 'Corsica') }
  let!(:out_of_scope) { Island.create!(name: 'Skull') }
  let!(:in_scope_tree) { Tree.create!(name: 'Pine', island: in_scope) }
  let!(:out_of_scope_tree) { Tree.create!(name: 'Oak', island: out_of_scope) }

  before do
    allow(ForestLiana::IpWhitelist).to receive(:retrieve) { true }
    allow(ForestLiana::IpWhitelist).to receive(:is_ip_whitelist_retrieved) { true }
    allow(ForestLiana::IpWhitelist).to receive(:is_ip_valid) { true }
    allow_any_instance_of(ForestLiana::Ability).to receive(:forest_authorize!) { true }
    Rails.cache.write('forest.has_permission', false)
    ForestLiana::ScopeManager.invalidate_scope_cache(16)
    allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
      'scopes' => scopes, 'related_record_scopes' => related_record_scopes, 'team' => { 'id' => '1', 'name' => 'Operations' }
    })
  end

  after { [Tree, Island, User].each(&:delete_all) }

  list_params = { fields: { 'Tree' => 'id,name' }, page: { 'number' => '1', 'size' => '10' },
                  searchExtended: '0', timezone: 'Europe/Paris' }

  read = {
    list: ['', {}, ->(body, name) { JSON.parse(body)['data'].map { |tree| tree['attributes']['name'] } == [name] }],
    count: ['/count', {}, ->(body, _) { JSON.parse(body) == { 'count' => 1 } }],
    csv: ['.csv', { header: 'id,name', filename: 'trees' }, ->(body, name) { body.lines.last.end_with?(",#{name}\n") }]
  }

  define_method(:select_all) do |parent, attributes = {}|
    { data: { attributes: {
      ids: [], collection_name: 'Tree', all_records: true, all_records_ids_excluded: [],
      parent_collection_id: parent.id.to_s, parent_collection_name: 'Island', parent_association_name: 'trees',
      all_records_subset_query: { 'fields[Tree]' => 'id,name', timezone: 'Europe/Paris' }
    }.merge(attributes) } }
  end

  define_method(:run_action) do |parent, attributes = {}|
    post '/forest/actions/test', params: select_all(parent, { smart_action_id: 'Tree-Test' }.merge(attributes)),
                                 headers: headers, as: :json
  end

  def expect_not_found
    expect(response.status).to eq(404), response.body
    expect(response.media_type).to eq('application/json')
    expect(JSON.parse(response.body)['errors'].map { |error| error['status'] }).to eq([404])
  end

  read.each do |route, (suffix, extra_params, served)|
    describe "the related #{route}" do
      define_method(:read_trees) do |id|
        get "/forest/Island/#{id}/relationships/trees#{suffix}", params: list_params.merge(extra_params), headers: headers
      end

      it 'answers for a parent within the scope' do
        read_trees(in_scope.id)

        expect(response.status).to eq(200)
        expect(served.call(response.body, 'Pine')).to be(true), response.body
      end

      it 'answers 404 for a parent outside the scope, as for one that does not exist' do
        read_trees(out_of_scope.id)
        expect_not_found
        body = response.body

        read_trees(0)
        expect_not_found
        expect(response.body).to eq(body)
      end

      context 'without a scope on the parent collection' do
        let(:scopes) { {} }

        it 'answers for every parent' do
          read_trees(out_of_scope.id)

          expect(response.status).to eq(200)
          expect(served.call(response.body, 'Oak')).to be(true), response.body
        end
      end
    end
  end

  describe 'a bulk delete selecting all the related records' do
    define_method(:delete_all_of) do |parent|
      delete '/forest/Tree', params: select_all(parent), headers: headers, as: :json
    end

    it 'deletes those of a parent within the scope' do
      delete_all_of(in_scope)

      expect(response.status).to eq(204)
      expect(Tree.pluck(:name)).to eq(['Oak'])
    end

    it 'answers 404 and deletes nothing for a parent outside the scope' do
      delete_all_of(out_of_scope)

      expect_not_found
      expect(Tree.pluck(:name)).to eq(%w[Pine Oak])
    end

    context 'without a scope on the parent collection' do
      let(:scopes) { {} }

      it 'deletes those of every parent' do
        delete_all_of(out_of_scope)

        expect(response.status).to eq(204)
        expect(Tree.pluck(:name)).to eq(['Pine'])
      end
    end
  end

  describe 'a dissociate selecting all the related records' do
    define_method(:dissociate_all_of) do |parent, query = '', attributes = {}|
      delete "/forest/Island/#{parent.id}/relationships/trees#{query}",
             params: select_all(parent, attributes), headers: headers, as: :json
    end

    it 'dissociates those of a parent within the scope' do
      dissociate_all_of(in_scope)

      expect(response.status).to eq(204)
      expect(in_scope_tree.reload.island).to be_nil
    end

    it 'answers 404 and changes nothing for a parent outside the scope' do
      ['', '?delete=true'].each do |query|
        dissociate_all_of(out_of_scope, query)

        expect_not_found
        expect(out_of_scope_tree.reload.island).to eq(out_of_scope)
      end
    end

    it 'follows the parent of the route, whatever parent the body names' do
      no_parent = { parent_collection_id: nil, parent_collection_name: nil, parent_association_name: nil }

      [no_parent, { parent_collection_id: in_scope.id.to_s }].each do |attributes|
        dissociate_all_of(out_of_scope, '', attributes)

        expect_not_found
        expect(out_of_scope_tree.reload.island).to eq(out_of_scope)
      end
    end

    it 'still reads the parent within the default scope of its model' do
      Island.send(:default_scope) { where.not(name: 'Corsica') }

      dissociate_all_of(in_scope)

      expect(response.status).to eq(500)
      expect(in_scope_tree.reload.island_id).to eq(in_scope.id)
    ensure
      Island.default_scopes = []
    end

    it 'answers 404 for a parent that does not exist' do
      dissociate_all_of(Island.new(id: 0))

      expect_not_found
    end
  end

  describe 'a smart action selecting all the related records' do
    it 'runs for a parent within the scope' do
      run_action(in_scope)

      expect(response.status).to eq(200)
      expect(JSON.parse(response.body)).to eq({ 'success' => 'You are OK.' })
    end

    it 'answers 404 without running for a parent outside the scope' do
      expect_any_instance_of(Forest::IslandsController).not_to receive(:test)

      run_action(out_of_scope)

      expect_not_found
    end

    it 'answers 404 for a parent outside the scope when no association is named' do
      expect_any_instance_of(Forest::IslandsController).not_to receive(:test)

      run_action(out_of_scope, parent_association_name: nil)

      expect_not_found
    end

    it 'answers 404 for an empty list as the parent id' do
      run_action(in_scope, parent_collection_id: [])

      expect_not_found
    end

    it 'runs for a parent collection backed by no model, which has no scope' do
      run_action(out_of_scope, parent_collection_name: 'NotAModel')

      expect(response.status).to eq(200)
    end

    context 'without a scope on the parent collection' do
      let(:scopes) { {} }

      it 'runs for every parent' do
        run_action(out_of_scope)

        expect(response.status).to eq(200)
      end
    end
  end

  describe 'the ids resolved from a select-all' do
    define_method(:ids_of) do |parent|
      ForestLiana::ResourcesGetter.get_ids_from_request(
        ActionController::Parameters.new(select_all(parent)), { 'id' => '38', 'rendering_id' => 16 }
      )
    end

    it 'are those of a parent within the scope' do
      expect(ids_of(in_scope)).to eq([in_scope_tree.id])
    end

    it 'are refused for a parent outside the scope' do
      expect { ids_of(out_of_scope) }.to raise_error(ForestLiana::Errors::HTTP404Error)
    end
  end

  describe 'the timezone of the scope on the parent collection' do
    let(:timezones) { [] }

    before do
      allow(ForestLiana::ScopeManager).to receive(:apply_scopes_on_records).and_wrap_original do |original, *args|
        timezones << args[3] if args[2] == 'Island'
        original.call(*args)
      end
    end

    after { expect(timezones.uniq).to eq(['Europe/Paris']) }

    it('is the one of a related list') do
      get "/forest/Island/#{in_scope.id}/relationships/trees", params: list_params, headers: headers
    end

    it('is the one of a smart action') { run_action(in_scope) }

    it('is the one of a dissociate') do
      delete "/forest/Island/#{in_scope.id}/relationships/trees",
             params: select_all(in_scope), headers: headers, as: :json
    end

    it('is the one of the query string when a dissociate names none') do
      delete "/forest/Island/#{in_scope.id}/relationships/trees?timezone=Europe/Paris",
             params: select_all(in_scope, all_records_subset_query: {}), headers: headers, as: :json
    end

    it('is the one of the query string when a bulk delete names none') do
      delete '/forest/Tree?timezone=Europe/Paris',
             params: select_all(in_scope, all_records_subset_query: {}), headers: headers, as: :json
    end
  end

  it 'reads the date filters of a select-all in the timezone of the query string' do
    allow(ForestLiana::OperatorDateIntervalParser).to receive(:new).and_call_original
    filters = { field: 'created_at', operator: 'today', value: nil }.to_json

    delete '/forest/Tree?timezone=Europe/Paris',
           params: select_all(in_scope, all_records_subset_query: { filters: filters }), headers: headers, as: :json

    expect(response.status).to eq(204)
    expect(ForestLiana::OperatorDateIntervalParser).to have_received(:new).with('Europe/Paris').at_least(:once)
    expect(ForestLiana::OperatorDateIntervalParser).not_to have_received(:new).with(nil)
  end

  describe 'a scope that does not apply to related records' do
    let(:related_record_scopes) { ['Tree'] }

    read.each do |route, (suffix, extra_params, served)|
      it "leaves the related #{route} of every parent" do
        get "/forest/Island/#{out_of_scope.id}/relationships/trees#{suffix}",
            params: list_params.merge(extra_params), headers: headers

        expect(response.status).to eq(200)
        expect(served.call(response.body, 'Oak')).to be(true), response.body
      end
    end

    it 'leaves a bulk delete' do
      delete '/forest/Tree', params: select_all(out_of_scope), headers: headers, as: :json

      expect(response.status).to eq(204)
      expect(Tree.pluck(:name)).to eq(['Pine'])
    end

    it 'leaves a dissociate' do
      delete "/forest/Island/#{out_of_scope.id}/relationships/trees",
             params: select_all(out_of_scope), headers: headers, as: :json

      expect(response.status).to eq(204)
      expect(out_of_scope_tree.reload.island).to be_nil
    end

    it 'leaves a smart action, a parent that does not exist included' do
      [out_of_scope, Island.new(id: 0)].each do |parent|
        run_action(parent)

        expect(response.status).to eq(200)
      end
    end
  end

  describe 'a parent with a composite primary key' do
    let!(:corsica) { User.create!(name: 'Corsica') }
    let!(:skull) { User.create!(name: 'Skull') }

    before do
      Tree.create!(name: 'Corsica')
      Tree.create!(name: 'Skull')
      # Rails only declares composite keys from 7.1 on, and the gem supports 6.1.
      allow(User).to receive(:primary_key).and_return(%w[id name])
    end

    define_method(:count_trees) do |*key|
      get "/forest/User/#{ERB::Util.url_encode(key.to_json)}/relationships/trees_by_name/count",
          params: { timezone: 'Europe/Paris' }, headers: headers
    end

    it 'answers within the scope' do
      count_trees(corsica.attributes['id'], 'Corsica')

      expect(response.status).to eq(200), response.body
      expect(JSON.parse(response.body)).to eq({ 'count' => 1 })
    end

    it 'answers 404 outside the scope' do
      count_trees(skull.attributes['id'], 'Skull')

      expect_not_found
    end
  end
end
