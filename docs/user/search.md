---
title: Searching recorded traffic
section: Basics
order: 4
summary: Find exchanges across the whole history with filters or a condition tree, group them, and share the search as a link.
verified: "0.1.0"
---

The monitor shows what is arriving now. **Search History** (the
**Search** page) runs over everything the tenant still keeps: it has no
live stream, every query is bounded by a time range, and the results
come from a separate, slower-tolerant database pool so a long search
cannot starve the proxy. The result rows are the same as the monitor's:
click one to expand it, and the **Actions** menu offers the same replay,
mock and spy shortcuts described in [exchange detail](recording.md#exchange-detail).

The page has two modes, switched with the **Simple Search** /
**Advanced Search** toggle in the filter panel, and two result views,
**Table** and **Tree**. Above both sits the timeline chart.

## Simple search

Simple search is the monitor's filter panel applied to history. Fill in
any of **Methods**, **URL**, **Body**, **Headers**, **Query Params**,
**Status**, **Protocol (Server)**, **Client Protocol**, **Min Time
(ms)** / **Max Time (ms)**, **Req Size** / **Resp Size**, **Exchange
ID**, **Connection ID** and **Time Range**, then press **Search**. Fields
combine with AND; inside a text field a bar separates alternatives
(`google|microsoft`). Nothing runs until you press **Search**, and
**Cancel** stops a search that is still scanning.

A search reads the time range newest-first in chunks rather than in one
query, so the first page of matches appears quickly. The status line
under the panel reports progress: *Scanning… ~N rows*, then either
*Searched all ~N rows* or *N matches found (~N rows scanned)* with a
**Search deeper** button that continues into older history. Scanning
stops on its own after 10,000 accumulated matches. Chunks adapt to the
database's speed: a chunk that answered in under two seconds is
followed by a larger one, one that took more than eight by a smaller one.

The table pages 20 rows at a time. Columns sort as on the monitor, with
one restriction: once the count for the range passes 100,000 rows only
**Timestamp** sorting is offered, because sorting a result set that size
on any other column would scan it whole. The lock icons on the headers
show when that applies.

## Advanced search

Advanced search builds a condition tree instead of a flat form. The root
group holds conditions and nested groups; each group has an **AND** /
**OR** combinator and a **NOT** toggle that negates the whole group.
**+ Add Condition** and **+ Add Group** extend a group, and conditions
can be dragged between groups.

| Field                                   | Operators                                                      |
|-----------------------------------------|----------------------------------------------------------------|
| **URL**, **Client IP**, **Proxy User** | contains, does not contain, equals, not equals           |
| **Exchange ID**                         | equals, not equals                                             |
| **Method**                              | equals, not equals, in, not in                                 |
| **Status Code**                         | equals, not equals, greater/less than (or equal), in, not in   |
| **Headers**, **Query Parameters**       | contains, does not contain, equals, not equals — with an optional **Key** and **Value** |
| **Request Body**, **Response Body**     | contains, does not contain                                     |
| **Response Time (ms)** (whole milliseconds), **Request Body Size**, **Response Body Size** (bytes) | equals, not equals, greater/less than (or equal) |
| **Client Protocol**, **Upstream Protocol** | equals, not equals, in, not in                              |
| **Test Result**                         | equals, not equals, in, not in                                 |
| **Test Executed**, **Rules Applied**    | equals                                                         |

The **Time Range** sits above the tree and applies to the whole query.
**Clear** empties the tree; **Search** runs it with the same chunked scan
and the same **Search deeper** continuation as simple search.

### Saved searches

**Save** stores the current tree under a name and an optional
description; when a saved search is loaded and then edited, the header
shows its name with *(modified)* and the button reads **Update**.
**Load** lists your own saved searches for the tenant plus those other
members shared; **Share with all users in this tenant** on the save
dialog makes yours visible to them. **New** starts from an empty tree. A
saved search belongs to the tenant it was saved in.

### The timeline

The chart above the filters plots the current query over the selected
range, one bucket at a time (from one second up to one day per bucket,
chosen from the range), and picks the graph from **Requests**, **Status
Codes** (2xx to 5xx as separate series), **Response Time** (average, P95,
max, client and upstream) and **Body Size** (average and maximum request
and response). Changing the graph does not rerun the search. Drag across
the chart to zoom: the selection becomes a custom **From Date** /
**To Date** range in the filters and the URL, and the search runs again
when you press **Search**. The chart can be collapsed, and its state is
kept in the URL.

## Tree view

**Tree** groups the current page of results in memory. It loads up to
1,000 rows per page instead of 20 so that grouping is meaningful, and
organises them by the keys shown as pills under **Organize by**: by
default **host** then **path**; **url**, **method** and **status** can be
added with **+ Add level**, removed with the pill's cross, and reordered
by dragging when there is more than one. **Sort page by** orders the rows
inside the groups by **Time**, **Host**, **Path**, **URL**, **Method** or
**Status**, ascending or descending.

A group's chevron expands it; holding Alt while clicking collapses the
group and everything beneath it, and **Collapse all** does the same for
the whole tree. Leaf rows expand into the same detail view as the
table. Grouping happens over the loaded page only, so a host with
exchanges on several pages appears on each of them.

## Sharing a search

Everything that defines the view is in the page URL, so copying the
address bar reproduces it for another member of the tenant:

| In the URL                          | What it carries                                           |
|-------------------------------------|-----------------------------------------------------------|
| `search_tab`                        | `simple` or `advanced`                                    |
| the simple filters                  | Each field as its own parameter, e.g. `url=`, `status=`   |
| `advanced_query`                    | The whole condition tree, encoded as Base64 JSON          |
| `time_range`, `date_from`, `date_to`| The range, including a range set by zooming the timeline  |
| `search_view`, `search_group_by`, `search_tree_sort`, `search_tree_dir` | Table or tree, the grouping keys and the sort |
| `search_expanded`, `search_tree_expanded`, `search_tree_exchanges` | Which rows and groups are open (the first fifty) |
| `search_sort`, `search_dir`         | The table sort                                            |
| `timeline_graph`, `timeline_collapsed`, `search_filters_collapsed`, `details_collapsed` | Chart and panel state |

Opening a shared link runs the search it describes, against the
viewer's own current tenant and subject to their own access, so masked
values stay masked.
For a query you will run again, a [saved search](#saved-searches) is
shorter than a link and can be shared with the whole tenant.

Scripts can search too: the MCP tool `search_http_proxy_logs` takes the
simple-search filters, and exchanges are readable through the JSON:API —
see [the MCP tools reference](reference-mcp-tools.md) and
[the JSON:API reference](reference-json-api.md).

## Screenshots

![Search simple](images/search-simple-light.png#gh-light-mode-only)
![Search simple](images/search-simple-dark.png#gh-dark-mode-only)

![Search advanced](images/search-advanced-light.png#gh-light-mode-only)
![Search advanced](images/search-advanced-dark.png#gh-dark-mode-only)
