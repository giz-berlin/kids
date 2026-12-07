/// Even though different [Sources](crate::interface::source::Source) and [Targets](crate::interface::target::Target)
/// may, in theory, use different identifiers, we demand at least one of the systems to be able
/// to store the identifier of the counterpart.
/// Typically, this means the Target should store the identifier provided by the Source, either
/// as Target identifier directly, or - if that's not possible - in a custom attribute.
/// This is required because we need to be able to match entities between Source and Target,
/// and alternatives such as matching by name are not reliable enough.
///
/// Currently, we enforce no restrictions on what that identifier should look like (for example,
/// a UUID format), but this custom type is intended to signal that we are not dealing with arbitrary
/// Strings here, but identifiers of *some* kind of shared format.
///
/// Specifically, we identified two issues that lead us to demand an identifier mapping:
///
/// ## Timing attack
/// 1. A group `admin` (ID `X`) is being deleted.
/// 2. Syncer is notified of change (1)
/// 3. A group `admin` (ID `Y`) is created again.
/// 4. Syncer is notified of change (3); this notification overtakes notification of (2)
///    for some reason (a race condition occurs)
/// 5. If we match groups by ID, this is not a problem. If we match by name instead, undefined
///    behavior occurs, and there is probably no group named `admin` in the target system until the
///    next full sync.
///
/// ## Access attack
/// 1. Source group `S` is created with mapping to a target group named `T`
/// 2. Malicious source group `S-hack` is created with mapping to a target group also named `T`
/// 3. If we only match by name, members of `S-hack` would receive access to `T` belonging to `S`,
///    even though `T` belonging to `S-hack` should really be a semantically different group, just with
///    the same name. Enforcing an ID mapping is necessary in order to notice and resolve the conflict here.
pub type SharedResourceIdentifier = String;

/// An error that indicates that a [`url`](url::Url) is `cannot-be-a-base`.
#[derive(Debug, thiserror::Error)]
#[error("The url '{url}' is cannot-be-a-base.")]
pub struct UrlIsCannotBeABase {
    url: url::Url,
}

impl From<url::Url> for UrlIsCannotBeABase {
    fn from(value: url::Url) -> Self {
        Self { url: value }
    }
}

/// A properly encoded URL path.
///
/// Use [`from_segments`](Self::from_segments) or
/// [`from_segments_and_query`](Self::from_segments_and_query) to create it.
///
/// It will use [`url::PathSegmentsMut::extend`] to append the `segments` in an encoded way
/// and [`url::form_urlencoded::Serializer::extend_pairs`] to append the `query_parameters` in an encoded way
/// to an existing [`url::Url`] using [`Self::build_url`].
#[derive(Debug, Clone)]
pub struct ApiPath {
    segments: Vec<String>,
    query_parameters: Vec<(String, String)>,
}

impl ApiPath {
    /// Initialize the [`ApiPath`] with the `segments` and no `query_parameters`.
    pub fn from_segments<const N: usize>(segments: [&str; N]) -> Self {
        Self {
            segments: segments.into_iter().map(str::to_owned).collect(),
            query_parameters: vec![],
        }
    }

    /// Initialize the [`ApiPath`] with the `segments` and the `query_parameters`.
    pub fn from_segments_and_query<const N: usize, const M: usize>(segments: [&str; N], query_parameters: [(&str, &str); M]) -> Self {
        Self {
            segments: segments.into_iter().map(str::to_owned).collect(),
            query_parameters: query_parameters.into_iter().map(|(key, value)| (key.to_owned(), value.to_owned())).collect(),
        }
    }

    /// Add an additional query paramter of the form `key=value`.
    pub fn add_query_parameter(&mut self, key: impl Into<String>, value: impl Into<String>) {
        self.query_parameters.push((key.into(), value.into()));
    }

    /// Prepend the existing path segments with `segments`.
    pub fn with_prepended_segments(mut self, segments: impl IntoIterator<Item = impl Into<String>>) -> Self {
        self.segments = {
            let mut segments = segments.into_iter().map(|s| s.into()).collect::<Vec<_>>();
            segments.extend(self.segments);
            segments
        };
        self
    }

    /// Construct a fully encoded [`Url`](url::Url) given the [`ApiPath`] and the `base_url`.
    ///
    /// Returns [`UrlIsCannotBeABase`] when `base_url` is cannot-be-a-base.
    pub fn build_url(self, mut base_url: url::Url) -> Result<url::Url, UrlIsCannotBeABase> {
        // We manually check once whether the URL is cannot-be-a-base.
        // Afterwards, we simply `expect` that this will not be an issue.
        if base_url.cannot_be_a_base() {
            return Err(base_url.into());
        }
        {
            let mut segments = base_url
                .path_segments_mut()
                .expect("We asserted above that `base_url` is not cannot-be-a-base.");
            segments.pop_if_empty().extend(self.segments);
        }
        {
            let mut query_parameters = base_url.query_pairs_mut();
            query_parameters.extend_pairs(self.query_parameters);
        }
        Ok(base_url)
    }
}
