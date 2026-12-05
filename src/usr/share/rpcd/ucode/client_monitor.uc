'use strict';

import { get_data, force_refresh } from 'luci.client_monitor.api';
import { update_check } from 'luci.client_monitor.update';

return {
	client_monitor: {
		get_data: { args: { client: '', interval: 0 }, call: request => get_data(request.args) },
		force_refresh: { args: {}, call: request => force_refresh(request.args) },
		update_check: { args: { force: false }, call: request => update_check(request.args || {}) }
	}
};
