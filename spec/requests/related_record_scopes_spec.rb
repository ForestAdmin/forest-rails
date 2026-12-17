require 'rails_helper'

describe 'Related records outside their collection scope', type: :request do
  before do
    allow(ForestLiana::IpWhitelist).to receive(:retrieve) { true }
    allow(ForestLiana::IpWhitelist).to receive(:is_ip_whitelist_retrieved) { true }
    allow(ForestLiana::IpWhitelist).to receive(:is_ip_valid) { true }
    allow_any_instance_of(ForestLiana::Ability).to receive(:forest_authorize!) { true }
    Rails.cache.write('forest.has_permission', false)
    ForestLiana::ScopeManager.invalidate_scope_cache(16)
    allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
      'scopes' => {
        'User' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => 'Michel' }] }
      },
      'related_record_scopes' => ['User'],
      'team' => { 'id' => '1', 'name' => 'Operations' }
    })
  end

  after do
    ActiveRecord::Base.connection.execute('DELETE FROM trees_users')
    [Tree, User, Island].each(&:delete_all)
  end

  token = JWT.encode({ id: 38, email: 'michael.kelso@that70.show', first_name: 'Michael',
                       last_name: 'Kelso', team: 'Operations', rendering_id: 16,
                       exp: Time.now.to_i + 2.weeks.to_i, permission_level: 'admin' },
                     ForestLiana.auth_secret, 'HS256')
  headers = { 'Accept' => 'application/json', 'Content-Type' => 'application/json',
              'Authorization' => "Bearer #{token}" }

  let!(:island) { Island.create!(name: 'Skull') }
  let!(:michel) { User.create!(name: 'Michel') }
  let!(:robert) { User.create!(name: 'Robert') }
  let!(:ginger) { Tree.create!(name: 'Ginger Tree', island: island, owner: robert, cutter: michel) }
  let!(:lemon) { Tree.create!(name: 'Lemon Tree', island: island, owner: michel, cutter: michel) }

  # The emptied owner, and whether the hidden user still appears anywhere in the included records.
  def served_owner
    body = JSON.parse(response.body)
    owner = body['data']['relationships']['owner']['data']
    leaked = (body['included'] || []).any? { |entry| entry['type'] == 'User' && entry['id'] == robert.id.to_s }

    [owner, leaked]
  end

  it 'serves an updated record with its out-of-scope owner emptied' do
    put "/forest/Tree/#{ginger.id}",
        params: { data: { type: 'Tree', id: ginger.id.to_s, attributes: { name: 'Renamed' } } },
        headers: headers, as: :json

    expect(response.status).to eq(200)
    expect(served_owner).to eq([nil, false])
  end

  it 'serves a created record with its out-of-scope owner emptied' do
    post '/forest/Tree',
         params: { data: { type: 'Tree', attributes: { name: 'Lemon Tree' },
                           relationships: { owner: { data: { type: 'User', id: robert.id.to_s } },
                                            cutter: { data: { type: 'User', id: michel.id.to_s } },
                                            island: { data: { type: 'Island', id: island.id.to_s } } } } },
         headers: headers, as: :json

    expect(response.status).to eq(200)
    expect(served_owner).to eq([nil, false])
  end

  it 'serves an in-scope owner unchanged on update' do
    put "/forest/Tree/#{lemon.id}",
        params: { data: { type: 'Tree', id: lemon.id.to_s, attributes: { name: 'Renamed' } } },
        headers: headers, as: :json

    expect(response.status).to eq(200)
    expect(JSON.parse(response.body)['data']['relationships']['owner']['data']).to eq({ 'type' => 'User', 'id' => michel.id.to_s })
  end

  describe 'reading a related field of a record outside its scope' do
    let(:auth_headers) { headers }
    def list(params)
      get '/forest/Tree', params: { fields: { 'Tree' => 'id,name' }, page: { 'number' => '1', 'size' => '10' },
                                    searchExtended: '0', timezone: 'Europe/Paris' }.merge(params), headers: auth_headers
      expect(response.status).to eq(200), response.body
      JSON.parse(response.body)['data'].map { |tree| tree['attributes']['name'] }
    end

    def owner_name(operator, value = nil)
      JSON.generate({ field: 'owner:name', operator: operator, value: value })
    end

    it 'matches it as empty in a filter' do
      expect(list(filters: owner_name('equal', 'Robert'))).to eq([])
      expect(list(filters: owner_name('blank'))).to eq(['Ginger Tree'])
      expect(list(filters: owner_name('equal', 'Michel'))).to eq(['Lemon Tree'])
    end

    it 'compares a numeric field as its type in a filter' do
      ids = JSON.generate({ field: 'owner:id', operator: 'in', value: "#{robert.id},#{michel.id}" })

      expect(list(filters: ids)).to eq(['Lemon Tree'])
    end

    it 'reads it as served when its scope does not apply to related records' do
      allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
        'scopes' => {
          'User' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => 'Michel' }] }
        },
        'related_record_scopes' => [],
        'team' => { 'id' => '1', 'name' => 'Operations' }
      })

      expect(list(filters: owner_name('equal', 'Robert'))).to eq(['Ginger Tree'])
    end

    it 'counts it as empty in a filter' do
      get '/forest/Tree/count', params: { filters: owner_name('equal', 'Robert'), timezone: 'Europe/Paris' }, headers: headers

      expect(JSON.parse(response.body)).to eq({ 'count' => 0 })
    end

    it 'sorts it with the empty values' do
      Tree.create!(name: 'Plum Tree', island: island, cutter: michel)

      expect(list(sort: 'owner.name').first(2)).to match_array(['Ginger Tree', 'Plum Tree'])
      expect(list(sort: '-owner.name').first).to eq('Lemon Tree')
    end

    it 'counts every record under a sort on it' do
      get '/forest/Tree/count', params: { sort: '-owner.name', timezone: 'Europe/Paris' }, headers: headers

      expect(response.status).to eq(200), response.body
      expect(JSON.parse(response.body)).to eq({ 'count' => Tree.count })
    end

    it 'counts every record under a sort on an unknown relation' do
      get '/forest/Tree/count', params: { sort: 'unknown.name', timezone: 'Europe/Paris' }, headers: headers

      expect(response.status).to eq(200), response.body
      expect(JSON.parse(response.body)).to eq({ 'count' => Tree.count })
    end

    def sql_of
      statements = []
      callback = ->(*, payload) { statements << payload[:sql] }
      ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') { yield }
      statements.join("\n")
    end

    it 'builds its visibility test once per field in a filter' do
      expect(ForestLiana::RelatedRecordScopes).to receive(:visible_condition).once.and_call_original
      filters = JSON.generate({ aggregator: 'or', conditions: [
        { field: 'owner:name', operator: 'equal', value: 'Robert' },
        { field: 'owner:name', operator: 'equal', value: 'Michel' }
      ] })

      expect(list(filters: filters)).to eq(['Lemon Tree'])
    end

    it 'reads the joined related column in a sort and a search' do
      sort = sql_of { list(sort: 'owner.name') }
      search = sql_of { list(search: 'Robert', searchExtended: '1') }

      expect(sort).not_to include('forest_visible_')
      expect(search).not_to include('END LIKE')
    end

    def owner_id(operator, value = nil)
      JSON.generate({ field: 'owner_id', operator: operator, value: value })
    end

    it 'reads its foreign key as empty in a filter and a sort' do
      Tree.create!(name: 'Plum Tree', island: island, cutter: michel)

      expect(list(filters: owner_id('equal', robert.id))).to eq([])
      expect(list(filters: owner_id('blank'))).to match_array(['Ginger Tree', 'Plum Tree'])
      expect(list(filters: owner_id('equal', michel.id))).to eq(['Lemon Tree'])
      expect(list(sort: 'owner_id').first(2)).to match_array(['Ginger Tree', 'Plum Tree'])
      expect(list(sort: '-owner_id').first).to eq('Lemon Tree')
    end

    it 'reads its foreign key as stored when its scope does not apply to related records' do
      allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
        'scopes' => {
          'User' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => 'Michel' }] }
        },
        'related_record_scopes' => [],
        'team' => { 'id' => '1', 'name' => 'Operations' }
      })

      expect(list(filters: owner_id('equal', robert.id))).to eq(['Ginger Tree'])
    end

    it 'matches a foreign key in a search only when its record is shown' do
      allow(ForestLiana::RelatedRecordScopes).to receive(:foreign_key_condition).and_call_original
      allow(ForestLiana::RelatedRecordScopes).to receive(:foreign_key_condition)
        .with(anything, 'name', anything, anything).and_return("#{Tree.quoted_table_name}.id = #{lemon.id}")

      expect(list(search: 'Tree')).to eq(['Lemon Tree'])
      expect(list(search: "o'Tree")).to eq([])
    end

    it 'leaves its rows out of a chart grouped on its foreign key' do
      expect(chart(type: 'Pie', groupByFieldName: 'owner_id')).to eq([{ 'key' => michel.id, 'value' => 1 }])
    end

    it 'never matches it in an extended search' do
      expect(list(search: 'Robert', searchExtended: '1')).to eq([])
      expect(list(search: 'Michel', searchExtended: '1')).to eq(['Lemon Tree'])
    end

    def chart(params)
      post '/forest/stats/Tree', params: JSON.dump({ sourceCollectionName: 'Tree', aggregator: 'Count',
                                                     timezone: 'Europe/Paris' }.merge(params)), headers: auth_headers
      expect(response.status).to eq(200), response.body
      JSON.parse(response.body)['data']['attributes']['value']
    end

    it 'matches it as empty in a chart filter' do
      expect(chart(type: 'Value', filter: owner_name('equal', 'Robert'))['countCurrent']).to eq(0)
      expect(chart(type: 'Value', filter: owner_name('equal', 'Michel'))['countCurrent']).to eq(1)
    end

    it 'matches it as empty in a line chart filter' do
      values = chart(type: 'Line', groupByFieldName: 'created_at', timeRange: 'Week',
                     filter: owner_name('equal', 'Robert'))

      expect(values.sum { |point| point['values']['value'] }).to eq(0)
    end

    it 'counts every record in a chart sent an empty filter' do
      expect(chart(type: 'Value', filter: '[]')['countCurrent']).to eq(2)
      expect(chart(type: 'Value', filter: 'null')['countCurrent']).to eq(2)
    end

    it 'leaves its rows out of a chart grouped on it' do
      Tree.create!(name: 'Plum Tree', island: island, cutter: michel)

      expect(chart(type: 'Pie', groupByFieldName: 'owner:name'))
        .to match_array([{ 'key' => 'Michel', 'value' => 1 }, { 'key' => nil, 'value' => 1 }])
    end

    it 'leaves its rows out of a chart counting it' do
      expect(chart(type: 'Pie', groupByFieldName: 'name', aggregateFieldName: 'owner:id'))
        .to eq([{ 'key' => 'Lemon Tree', 'value' => 1 }])
    end

    def scope_users(condition)
      allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
        'scopes' => { 'User' => { 'aggregator' => 'or', 'conditions' => [condition] } },
        'related_record_scopes' => ['User'],
        'team' => { 'id' => '1', 'name' => 'Operations' }
      })
    end

    it 'applies a related scope that goes through a relation' do
      michel.favourite_trees << lemon
      scope_users({ 'field' => 'favourite_trees:name', 'operator' => 'equal', 'value' => 'Lemon Tree' })

      expect(list(filters: owner_name('equal', 'Robert'))).to eq([])
      expect(list(filters: owner_name('equal', 'Michel'))).to eq(['Lemon Tree'])
    end

    it 'applies a related scope whose value holds punctuation' do
      scope_users({ 'field' => 'name', 'operator' => 'in', 'value' => ['Michel', 'who? :me'] })

      expect(list(filters: owner_name('equal', 'Robert'))).to eq([])
      expect(list(search: 'Robert', searchExtended: '1')).to eq([])
      expect(list(search: 'Michel', searchExtended: '1')).to eq(['Lemon Tree'])
    end

    it 'keeps the meaning of a scope on the listed collection' do
      allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
        'scopes' => {
          'User' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => 'Michel' }] },
          'Tree' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'owner:name', 'operator' => 'equal', 'value' => 'Robert' }] }
        },
        'related_record_scopes' => ['User'],
        'team' => { 'id' => '1', 'name' => 'Operations' }
      })

      expect(list({})).to eq(['Ginger Tree'])
    end

    describe 'on the foreign key the related record holds' do
      let(:flagged) { ['Island'] }

      # Trees reach a location through their island, and the location holds the island's key.
      before do
        allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
          'scopes' => {
            'Island' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => 'Shown' }] }
          },
          'related_record_scopes' => flagged,
          'team' => { 'id' => '1', 'name' => 'Operations' }
        })
        [[island, 'Skull'], [other, 'Other'], [shown, 'Shown']].each do |record, name|
          Location.create!(island: record, coordinates: name == 'Shown' ? 'north beach' : "#{name} spot")
        end
        Tree.create!(name: 'Plum Tree', island: shown, owner: michel, cutter: michel)
        Tree.create!(name: 'Bare Tree', island: nil, owner: michel, cutter: michel)
        Tree.create!(name: 'Fig Tree', island: other, owner: michel, cutter: michel)
      end

      after { Location.delete_all }

      let(:shown) { Island.create!(name: 'Shown') }
      let(:other) { Island.create!(name: 'Other') }
      let(:unserved) { ['Ginger Tree', 'Lemon Tree', 'Bare Tree', 'Fig Tree'] }

      def island_id(operator, value = nil)
        { field: 'location:island_id', operator: operator, value: value }
      end

      # The relations these models have for the test, whether asked of the model or of its records.
      def declare_belongs_to(relations)
        allow(ForestLiana::SchemaUtils).to receive(:belongs_to_associations).and_wrap_original do |original, model|
          relations[model.respond_to?(:klass) ? model.klass : model] || original.call(model)
        end
      end

      def list_by(condition)
        list(filters: JSON.generate(condition))
      end

      it 'reads it as the relation is served in a filter' do
        expect(list_by(island_id('equal', island.id))).to eq([])
        expect(list_by(island_id('equal', shown.id))).to eq(['Plum Tree'])
        expect(list_by(island_id('not_equal', shown.id))).to eq([])
        expect(list_by(island_id('greater_than', 0))).to eq(['Plum Tree'])
        expect(list_by(island_id('in', "#{island.id},#{shown.id}"))).to eq(['Plum Tree'])
        expect(list_by(island_id('present'))).to eq(['Plum Tree'])
        expect(list_by(island_id('blank'))).to match_array(unserved)
        expect(list_by(aggregator: 'or', conditions: [island_id('equal', island.id), island_id('equal', shown.id)]))
          .to eq(['Plum Tree'])
      end

      it 'reads it as the relation is served in a filter through a has-many relation' do
        users_by = lambda do |id|
          get '/forest/User', params: { fields: { 'User' => 'id,name' }, page: { 'number' => '1', 'size' => '10' }, timezone: 'Europe/Paris',
                                        filters: JSON.generate({ field: 'trees_by_name:island_id', operator: 'equal', value: id }) }, headers: auth_headers
          expect(response.status).to eq(200), response.body
          JSON.parse(response.body)['data'].map { |user| user['attributes']['name'] }
        end

        ['Fig Tree', 'Plum Tree'].each { |name| User.create!(name: name) }

        expect(users_by.call(other.id)).to eq([])
        expect(users_by.call(shown.id)).to eq(['Plum Tree'])
      end

      it 'keeps reading the other fields of the related record' do
        expect(list_by(field: 'location:coordinates', operator: 'equal', value: 'Other spot')).to eq(['Fig Tree'])
      end

      it 'filters a value chart as the relation is served' do
        expect(chart(type: 'Value', filter: JSON.generate(island_id('equal', island.id)))['countCurrent']).to eq(0)
        expect(chart(type: 'Value', filter: JSON.generate(island_id('equal', shown.id)))['countCurrent']).to eq(1)
      end

      # The only key served comes first or last, and the next sort orders the others.
      def expect_served_order
        expect(list(sort: '-location.island_id,name')).to eq(['Plum Tree'] + unserved.sort)
        expect(list(sort: 'location.island_id,-name')).to eq(unserved.sort.reverse + ['Plum Tree'])
      end

      it 'sorts on it as the relation is served' do
        expect_served_order
      end

      it 'sorts on it through the derived table MySQL needs' do
        allow(Tree.connection).to receive(:adapter_name).and_return('Mysql2')

        expect_served_order
        expect(sql_of { list(sort: 'location.island_id') }).to include('forest_visible_')
      end

      it 'sorts on two fields of one related record through the derived tables MySQL needs' do
        allow(Tree.connection).to receive(:adapter_name).and_return('Mysql2')
        scope_both('contains', 'spot')
        sql = sql_of { expect(list(sort: '-location.coordinates,location.island_id,name').first).to eq('Ginger Tree') }

        aliases = sql.scan(/forest_visible_\w+/).uniq
        expect(aliases.size).to eq(2)
        expect(aliases.map(&:length)).to all(be <= 64)
      end

      it 'sorts on it through a belongs_to with the derived table MySQL needs' do
        site = ActiveRecord::Reflection.create(:belongs_to, :site, nil, { class_name: 'Location', foreign_key: 'island_id' }, Tree)
        declare_belongs_to(Tree => [site])
        allow(Tree.connection).to receive(:adapter_name).and_return('Mysql2')
        [['Plum Tree', shown], ['Fig Tree', other]].each do |name, record|
          Tree.where(name: name).update_all(island_id: Location.find_by(island_id: record.id).id)
        end

        join, column = ForestLiana::RelatedRecordScopes.sort_column(
          site, 'locations', 'locations.island_id', { 'id' => '38', 'rendering_id' => 16 }, 'Europe/Paris', field: 'island_id'
        )
        read = Tree.joins('LEFT JOIN locations ON locations.id = trees.island_id').joins(join)
                   .where(name: ['Plum Tree', 'Fig Tree']).pluck(:name, Arel.sql(column)).to_h

        expect(read).to eq('Plum Tree' => shown.id, 'Fig Tree' => nil)
      end

      it 'groups a chart on it as the relation is served' do
        expect(chart(type: 'Pie', groupByFieldName: 'location:island_id'))
          .to match_array([{ 'key' => shown.id, 'value' => 1 }, { 'key' => nil, 'value' => 1 }])
      end

      it 'keeps the rows whose related record holds no key in the empty group of a chart' do
        User.create!(name: 'Bare Tree')
        User.create!(name: 'Plum Tree')

        post '/forest/stats/User', params: JSON.dump({ sourceCollectionName: 'User', aggregator: 'Count', timezone: 'Europe/Paris', type: 'Pie',
                                                       groupByFieldName: 'trees_by_name:island_id',
                                                       filter: JSON.generate({ field: 'trees_by_name:name', operator: 'present', value: nil }) }), headers: auth_headers

        expect(response.status).to eq(200), response.body
        expect(JSON.parse(response.body)['data']['attributes']['value'])
          .to match_array([{ 'key' => shown.id, 'value' => 1 }, { 'key' => nil, 'value' => 1 }])
      end

      it 'counts it in a chart as the relation is served' do
        expect(chart(type: 'Pie', groupByFieldName: 'name', aggregateFieldName: 'location:island_id'))
          .to include({ 'key' => 'Plum Tree', 'value' => 1 })
        expect(chart(type: 'Pie', groupByFieldName: 'name', aggregateFieldName: 'location:island_id').map { |row| row['key'] })
          .not_to include('Fig Tree', 'Lemon Tree', 'Ginger Tree')
      end

      it 'matches it in an extended search only when its record is shown' do
        allow(ForestLiana::RelatedRecordScopes).to receive(:foreign_key_condition).and_call_original
        allow(ForestLiana::RelatedRecordScopes).to receive(:foreign_key_condition)
          .with(Location, 'coordinates', hash_including('id' => 38), 'Europe/Paris').and_return("#{Location.quoted_table_name}.island_id = #{shown.id}")

        expect(list(search: 'spot', searchExtended: '1')).to eq([])
        expect(list(search: 'beach', searchExtended: '1')).to eq(['Plum Tree'])
      end

      def scope_both(operator, value)
        allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
          'scopes' => {
            'Island' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => 'Shown' }] },
            'Location' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'coordinates', 'operator' => operator, 'value' => value }] }
          },
          'related_record_scopes' => ['Island', 'Location'],
          'team' => { 'id' => '1', 'name' => 'Operations' }
        })
      end

      it 'reads it only when both the related record and the one it points at are shown' do
        scope_both('equal', 'Other spot')
        expect(list_by(island_id('present'))).to eq([])

        scope_both('equal', 'north beach')
        expect(list_by(island_id('present'))).to eq(['Plum Tree'])
      end

      it 'reads each field of a related record on its own in one filter' do
        expect(list_by(aggregator: 'or', conditions: [
                         { field: 'location:coordinates', operator: 'equal', value: 'north beach' }, island_id('equal', other.id)
                       ])).to eq(['Plum Tree'])
      end

      it 'reads a key two relations share through each of them' do
        keeper = ->(model) { ActiveRecord::Reflection.create(:belongs_to, :keeper, nil, { class_name: 'User', foreign_key: 'island_id' }, model) }
        declare_belongs_to([Location, Tree].to_h { |model| [model, [keeper.call(model), model.reflect_on_association(:island)]] })

        expect(list_by(island_id('present'))).to eq(['Plum Tree'])
        expect(list_by(field: 'island_id', operator: 'present', value: nil)).to eq(['Plum Tree'])
        expect(list(sort: '-island_id').first).to eq('Plum Tree')
        allow(Tree.connection).to receive(:adapter_name).and_return('Mysql2')
        expect(list(sort: '-island_id').first).to eq('Plum Tree')

        named = ->(name) { { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => name }] } }
        User.find_or_initialize_by(id: other.id).update!(name: 'Keeper')
        allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
          'scopes' => { 'Island' => named.call('Shown'), 'User' => named.call('Keeper') },
          'related_record_scopes' => ['Island', 'User'], 'team' => { 'id' => '1', 'name' => 'Operations' }
        })
        expect(list_by(island_id('present'))).to eq([])
        expect(list_by(field: 'island_id', operator: 'present', value: nil)).to eq([])

        declare_belongs_to(Tree => [Tree.reflect_on_association(:island), keeper.call(Tree)])
        joins = sql_of { list(sort: 'island_id,island.name') }.scan(/\) (?:AS )?["`](forest_visible_\w+)["`] ON/).flatten
        expect(joins.size).to eq(2)
        expect(joins.uniq).to eq(joins)
      end

      it 'tests a key shared with a relation to a subclass on the records of that subclass only' do
        stub_const('Town', Class.new(Location) { self.inheritance_column = 'coordinates' })
        relations = { town: 'Town', site: 'Location' }.map do |name, class_name|
          ActiveRecord::Reflection.create(:belongs_to, name, nil, { class_name: class_name, foreign_key: 'island_id' }, Tree)
        end
        declare_belongs_to(Tree => relations)
        Location.find_or_initialize_by(id: shown.id).update!(coordinates: 'Town')
        allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
          'scopes' => { 'Town' => { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'id', 'operator' => 'equal', 'value' => 0 }] } },
          'related_record_scopes' => ['Town'], 'team' => { 'id' => '1', 'name' => 'Operations' }
        })

        others = Tree.where.not(island_id: [nil, shown.id]).pluck(:name)
        expect(others).not_to be_empty
        expect(list_by(field: 'island_id', operator: 'present', value: nil)).to match_array(others)

        hometown = ActiveRecord::Reflection.create(:belongs_to, :hometown, nil, { class_name: 'Town', foreign_key: 'island_id' }, Tree)
        declare_belongs_to(Tree => [relations.first, hometown])
        expect(list_by(field: 'island_id', operator: 'present', value: nil)).to eq([])
      end

      it 'reads it on a related record that has no primary key' do
        allow(Location).to receive(:primary_key).and_return(nil)

        expect(list_by(island_id('present'))).to eq(['Plum Tree'])
        expect_served_order
        expect(chart(type: 'Pie', groupByFieldName: 'location:island_id'))
          .to match_array([{ 'key' => shown.id, 'value' => 1 }, { 'key' => nil, 'value' => 1 }])
      end

      it 'keeps the matches of a filter through a has-many relation whose own scope applies to related records' do
        scope_trees = { 'aggregator' => 'and', 'conditions' => [{ 'field' => 'name', 'operator' => 'equal', 'value' => 'Plum Tree' }] }
        allow(ForestLiana::ScopeManager).to receive(:fetch_scopes).and_return({
          'scopes' => { 'Tree' => scope_trees }, 'related_record_scopes' => ['Tree'], 'team' => { 'id' => '1', 'name' => 'Operations' }
        })
        User.create!(name: 'Fig Tree')

        get '/forest/User', params: { fields: { 'User' => 'id,name' }, page: { 'number' => '1', 'size' => '10' }, timezone: 'Europe/Paris',
                                      filters: JSON.generate({ field: 'trees_by_name:name', operator: 'equal', value: 'Fig Tree' }) }, headers: auth_headers

        expect(JSON.parse(response.body)['data'].map { |user| user['attributes']['name'] }).to eq(['Fig Tree'])
      end

      it 'matches it through a has-many relation in an extended search only when its record is shown' do
        allow(ForestLiana::RelatedRecordScopes).to receive(:foreign_key_condition).and_call_original
        allow(ForestLiana::RelatedRecordScopes).to receive(:foreign_key_condition)
          .with(Tree, 'name', { 'id' => '38' }, 'Europe/Paris').and_return("#{Tree.quoted_table_name}.island_id = #{shown.id}")
        collection = ForestLiana::Model::Collection.new(name: 'Island', fields: [], search_fields: ['trees.name'])
        params = ActiveSupport::HashWithIndifferentAccess.new(search: 'tree', searchExtended: '1', timezone: 'Europe/Paris')

        records = ForestLiana::SearchQueryBuilder.new(params, [], collection, { 'id' => '38' }).perform(Island.all)

        expect(records.joins(:trees).distinct.pluck(:name)).to eq(['Shown'])
      end

      it 'accepts a smart field and a smart relation in a sort' do
        allow(ForestLiana::SchemaHelper).to receive(:is_smart_field?).and_call_original
        ['score', 'rank'].each { |name| allow(ForestLiana::SchemaHelper).to receive(:is_smart_field?).with(Tree, name).and_return(true) }

        ['score', 'rank:name'].each { |path| expect { ForestLiana::FieldPath.assert_column!(Tree, path) }.not_to raise_error }
      end

      it 'refuses a table name in a sort when a smart relation has the same name' do
        allow(ForestLiana::SchemaHelper).to receive(:is_smart_field?).and_call_original
        ['trees', 'Trees'].each do |name|
          allow(ForestLiana::SchemaHelper).to receive(:is_smart_field?).with(Tree, name).and_return(true)

          expect { ForestLiana::FieldPath.assert_column!(Tree, "#{name}:island_id") }.to raise_error(ForestLiana::Errors::HTTP422Error)
        end
      end

      it 'accepts only the names the models hold' do
        statuses = [
          { filters: JSON.generate({ field: 'location:COORDINATES:id', operator: 'present', value: nil }) },
          { sort: 'location.COORDINATES' }, { sort: 'NAME' }
        ].map do |params|
          get '/forest/Tree', params: { fields: { 'Tree' => 'id,name' }, page: { 'number' => '1', 'size' => '10' }, timezone: 'Europe/Paris' }.merge(params), headers: auth_headers
          response.status
        end
        statuses += ['location:COORDINATES', 'NAME'].map do |field|
          post '/forest/stats/Tree', params: JSON.dump({ sourceCollectionName: 'Tree', aggregator: 'Count', timezone: 'Europe/Paris', type: 'Pie',
                                                         groupByFieldName: field }), headers: auth_headers
          response.status
        end

        expect(statuses).to eq([422] * 5)
      end

      context 'when the scope does not apply to related records' do
        let(:flagged) { [] }

        it 'reads it as stored' do
          expect(list_by(island_id('equal', other.id))).to eq(['Fig Tree'])
          expect(chart(type: 'Pie', groupByFieldName: 'location:island_id')).to include({ 'key' => other.id, 'value' => 1 })
        end
      end
    end
  end
end
