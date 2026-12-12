import 'package:kazumi/services/platform/tv_mode.dart';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:kazumi/request/core/network_exception.dart';

import 'package:mobx/mobx.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/modules/search/image_search_module.dart';
import 'package:kazumi/modules/search/search_history_module.dart';
import 'package:kazumi/repositories/collect_repository.dart';
import 'package:kazumi/repositories/search_history_repository.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/request/apis/trace_api.dart';
import 'package:kazumi/utils/search_parser.dart';

part 'search_controller.g.dart';

class SearchPageController = _SearchPageController with _$SearchPageController;

abstract class _SearchPageController with Store {
  static const int _searchPageSize = 20;
  static const int _maxPagesPerSearch = 3;

  _SearchPageController(
    this._collectRepository,
    this._searchHistoryRepository,
  );

  final ICollectRepository _collectRepository;
  final ISearchHistoryRepository _searchHistoryRepository;

  int _searchOffset = 0;
  int _searchGeneration = 0;
  CancelToken? _request;
  String failureMessage = '搜索请求失败';
  // Keep one successful first page in this route only. Never cache failures.
  ({String query, DateTime at, BangumiSearchPage page})? _lastPage;

  void cancelSearch() {
    _searchGeneration++;
    _request?.cancel('Search closed');
    _request = null;
    _lastPage = null;
    runInAction(() => isLoading = false);
  }

  void _describeFailure(Object error) {
    failureMessage = switch (error) {
      NetworkException(
        type: NetworkExceptionType.connectionTimeout ||
            NetworkExceptionType.receiveTimeout ||
            NetworkExceptionType.sendTimeout
      ) =>
        '搜索超时，请重试',
      NetworkException(type: NetworkExceptionType.connectionError) =>
        '无法连接搜索服务，请检查网络',
      NetworkException(
        type:
            NetworkExceptionType.badResponse || NetworkExceptionType.parseError
      ) =>
        '搜索服务暂不可用',
      _ => '搜索请求失败',
    };
  }

  bool hasMoreSearchResults = true;

  @observable
  bool isLoading = false;

  @observable
  bool isTimeOut = false;

  @observable
  bool notShowWatchedBangumis = false;

  @observable
  bool notShowAbandonedBangumis = false;

  @observable
  ObservableList<BangumiItem> bangumiList = ObservableList.of([]);

  @observable
  ObservableList<SearchHistory> searchHistories = ObservableList.of([]);

  @observable
  bool isImageSearching = false;

  @observable
  String imageSearchError = '';

  @observable
  ObservableList<ResultItem> imageSearchResults = ObservableList.of([]);

  @action
  void loadSearchHistories() {
    final histories = _searchHistoryRepository.getAllHistories();
    searchHistories.clear();
    searchHistories.addAll(histories);
  }

  @action
  Future<void> searchBangumi(String input, {String type = 'add'}) async {
    if (type == 'add' && (isLoading || !hasMoreSearchResults)) return;
    final generation = type == 'add' ? _searchGeneration : ++_searchGeneration;
    _request?.cancel('Search replaced');
    final token = _request = CancelToken();
    final private = _collectRepository.getPrivateMode();
    if (private) _lastPage = null;
    void onFailure(Object error) {
      if (generation == _searchGeneration) _describeFailure(error);
    }

    failureMessage = '搜索请求失败';
    isLoading = true;
    isTimeOut = false;
    if (type != 'add') {
      bangumiList.clear();
      _searchOffset = 0;
      hasMoreSearchResults = true;
      if (!private && input.trim().isNotEmpty) {
        await _searchHistoryRepository.deleteDuplicates(input);
        if (_searchHistoryRepository.isHistoryFull(10)) {
          await _searchHistoryRepository.deleteOldest();
        }
        await _searchHistoryRepository.saveHistory(input);
        loadSearchHistories();
      }
    }
    if (generation != _searchGeneration) return;
    final filterState = SearchParser(input).toFilterState();
    final id = int.tryParse(filterState.id);
    if (id != null) {
      final item = await BangumiApi.getBangumiInfoByID(id,
          cancelToken: token, onFailure: onFailure);
      if (generation != _searchGeneration) return;
      if (item != null) {
        bangumiList.add(item);
      }
      hasMoreSearchResults = false;
      isLoading = false;
      isTimeOut = bangumiList.isEmpty;
      return;
    }
    var pagesFetched = 0;
    do {
      final cached = _lastPage;
      final reuse = type != 'add' &&
          _searchOffset == 0 &&
          cached != null &&
          cached.query == input &&
          DateTime.now().difference(cached.at) < const Duration(seconds: 30);
      final page = reuse
          ? cached.page
          : await BangumiApi.bangumiSearch(filterState.keyword,
              cancelToken: token,
              onFailure: onFailure,
              tags: filterState.tags,
              limit: _searchPageSize,
              offset: _searchOffset,
              sort: filterState.sort,
              dateRange: filterState.effectiveDateRange,
              rankRange: filterState.rankRange,
              scoreRange: filterState.scoreRange,
              weekdays: filterState.weekdays);
      // Discard stale responses before mutating the current search.
      if (generation != _searchGeneration) return;
      if (page == null) {
        if (TvMode.enabled) isTimeOut = true;
        break;
      }
      if (!reuse && !private && _searchOffset == 0 && page.items.isNotEmpty) {
        _lastPage = (query: input, at: DateTime.now(), page: page);
      }
      pagesFetched++;
      _searchOffset += page.rawCount;
      hasMoreSearchResults = page.rawCount == _searchPageSize;
      final existingIds = bangumiList.map((item) => item.id).toSet();
      final newItems =
          page.items.where((item) => existingIds.add(item.id)).toList();
      if (newItems.isNotEmpty) {
        bangumiList.addAll(newItems);
        break;
      }
    } while (hasMoreSearchResults && pagesFetched < _maxPagesPerSearch);
    isLoading = false;
    if (!TvMode.enabled) {
      isTimeOut =
          bangumiList.isEmpty && (pagesFetched == 0 || !hasMoreSearchResults);
    }
  }

  @action
  Future<void> deleteSearchHistory(SearchHistory history) async {
    await _searchHistoryRepository.deleteHistory(history);
    loadSearchHistories();
  }

  @action
  Future<void> clearSearchHistory() async {
    await _searchHistoryRepository.clearAllHistories();
    loadSearchHistories();
  }

  @action
  void clearImageSearchState() {
    isImageSearching = false;
    imageSearchError = '';
    imageSearchResults.clear();
  }

  @action
  Future<void> searchImageByFile(File imageFile) async {
    isImageSearching = true;
    imageSearchError = '';
    imageSearchResults.clear();
    try {
      final result = await TraceApi.searchAnimeByImageFile(imageFile);
      imageSearchResults.addAll(result.result ?? []);
      if (result.error != null && result.error!.isNotEmpty) {
        imageSearchError = result.error!;
      } else if (imageSearchResults.isEmpty) {
        imageSearchError = '未找到匹配结果';
      }
    } catch (e) {
      imageSearchError = '图片搜索失败，请稍后重试';
    } finally {
      isImageSearching = false;
    }
  }

  @action
  Future<void> searchImageByUrl(String imageUrl) async {
    isImageSearching = true;
    imageSearchError = '';
    imageSearchResults.clear();
    try {
      final result = await TraceApi.searchAnimeByImageUrl(imageUrl);
      imageSearchResults.addAll(result.result ?? []);
      if (result.error != null && result.error!.isNotEmpty) {
        imageSearchError = result.error!;
      } else if (imageSearchResults.isEmpty) {
        imageSearchError = '未找到匹配结果';
      }
    } catch (e) {
      imageSearchError = '图片搜索失败，请检查图片地址或稍后重试';
    } finally {
      isImageSearching = false;
    }
  }

  @action
  Future<void> setNotShowWatchedBangumis(bool value) async {
    notShowWatchedBangumis = value;
  }

  @action
  Future<void> setNotShowAbandonedBangumis(bool value) async {
    notShowAbandonedBangumis = value;
  }

  Set<int> loadWatchedBangumiIds() {
    return _collectRepository.getBangumiIdsByType(CollectType.watched);
  }

  Set<int> loadAbandonedBangumiIds() {
    return _collectRepository.getBangumiIdsByType(CollectType.abandoned);
  }
}
